import 'dart:async';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:workmanager/workmanager.dart';

import '../manager/offline_sync_manager.dart';

/// Builds a fully wired [OfflineSyncManager] inside a background isolate.
///
/// Closures cannot cross isolates, so this runs in the background isolate
/// itself: open your store, build your adapter and return the manager.
typedef BackgroundManagerFactory = Future<OfflineSyncManager> Function();

/// Handles a background task that is not one of this package's tasks.
typedef OtherBackgroundTaskHandler = Future<bool> Function(
    String taskName, Map<String, dynamic>? inputData);

/// Runs queued sync work from Android WorkManager.
///
/// WorkManager starts a fresh Dart isolate and calls a *top-level* function
/// that the app registers. Put one in your app (next to `main`) and hand it
/// to [BackgroundSyncManager]:
///
/// ```dart
/// @pragma('vm:entry-point')
/// void offlineSyncDispatcher() {
///   OfflineSyncWorker.handle(() async {
///     final store = SqliteSyncStore(databaseFactory: databaseFactory);
///     await store.initialize();
///     return OfflineSyncManager(store: store, adapter: MyAdapter());
///   });
/// }
/// ```
///
/// When the app is already running in the same process, the background job
/// does not open the queue a second time. It asks the app's own manager to
/// sync instead (see [attachForeground]), so the two isolates never write to
/// the same store at once.
class OfflineSyncWorker {
  OfflineSyncWorker._();

  /// WorkManager task name for the periodic sync.
  static const String periodicTaskName = 'flutter_offline_sync_background_task';

  /// WorkManager task name for the one-off "sync when back online" job.
  static const String oneOffTaskName = 'flutter_offline_sync_one_off_task';

  /// Name the foreground manager registers under in [IsolateNameServer].
  static const String foregroundPortName = 'flutter_offline_sync_manager.fg';

  /// Default time budget for one run. Android stops a worker after
  /// 10 minutes, so this leaves room to shut down cleanly.
  static const Duration defaultTimeout = Duration(minutes: 9);

  /// How long to wait for a running app to answer a handoff request.
  static const Duration defaultHandoffTimeout = Duration(seconds: 3);

  static const String _ack = 'ack';

  /// Whether [taskName] is one of the tasks this package schedules.
  static bool isSyncTask(String taskName) =>
      taskName == periodicTaskName || taskName == oneOffTaskName;

  /// Registers the WorkManager task handler. Call this as the body of the
  /// app's top-level `@pragma('vm:entry-point')` dispatcher.
  ///
  /// [onOtherTask] receives tasks the app schedules itself, since an app can
  /// have only one WorkManager dispatcher.
  static void handle(
    BackgroundManagerFactory createManager, {
    Duration timeout = defaultTimeout,
    OtherBackgroundTaskHandler? onOtherTask,
    Future<void> Function()? onFinished,
  }) {
    Workmanager().executeTask(
      (taskName, inputData) => run(
        taskName,
        createManager,
        inputData: inputData,
        timeout: timeout,
        onOtherTask: onOtherTask,
        onFinished: onFinished,
      ),
    );
  }

  /// Runs one background task and returns the value WorkManager expects:
  /// `true` when the work is done, `false` to have WorkManager retry later
  /// with backoff.
  ///
  /// It returns `false` when the manager could not be built, the sync was
  /// skipped (offline, paused, circuit open) or the run hit [timeout].
  /// Individual task failures are not a reason to retry the whole job: the
  /// queue keeps its own per-task backoff.
  ///
  /// This does not touch any platform channel, so it can be unit tested.
  static Future<bool> run(
    String taskName,
    BackgroundManagerFactory createManager, {
    Map<String, dynamic>? inputData,
    Duration timeout = defaultTimeout,
    Duration handoffTimeout = defaultHandoffTimeout,
    OtherBackgroundTaskHandler? onOtherTask,
    Future<void> Function()? onFinished,
  }) async {
    if (!isSyncTask(taskName)) {
      if (onOtherTask == null) return true;
      try {
        return await onOtherTask(taskName, inputData);
      } catch (_) {
        return false;
      }
    }

    final handedOff = await _handOffToForeground(handoffTimeout, timeout);
    if (handedOff != null) return handedOff;

    OfflineSyncManager? manager;
    try {
      manager = await createManager();
      return await manager.runBackgroundSync().timeout(timeout);
    } on TimeoutException {
      // The queue is at-least-once, so stopping mid-sync is safe: unconfirmed
      // tasks stay pending and go out on the next run.
      return false;
    } catch (_) {
      return false;
    } finally {
      manager?.dispose();
      if (onFinished != null) {
        try {
          await onFinished();
        } catch (_) {}
      }
    }
  }

  /// Lets background runs hand their work to this (foreground) [manager]
  /// while the app is alive. Call it once after building the app's manager
  /// and call [ForegroundSyncHandle.detach] when you dispose it.
  ///
  /// Only one manager can be attached per process; attaching again replaces
  /// the previous one.
  static ForegroundSyncHandle attachForeground(OfflineSyncManager manager) {
    final port = ReceivePort();
    final handle = ForegroundSyncHandle._(port);
    port.listen((message) async {
      if (message is! SendPort) return;
      message.send(_ack);
      var ok = false;
      try {
        ok = await manager.runBackgroundSync();
      } catch (_) {}
      message.send(ok);
    });
    IsolateNameServer.removePortNameMapping(foregroundPortName);
    IsolateNameServer.registerPortWithName(port.sendPort, foregroundPortName);
    return handle;
  }

  /// Returns the foreground's result, or null if no live app answered and
  /// the background isolate should sync on its own.
  static Future<bool?> _handOffToForeground(
      Duration ackTimeout, Duration resultTimeout) async {
    final SendPort? foreground;
    try {
      foreground = IsolateNameServer.lookupPortByName(foregroundPortName);
    } catch (_) {
      return null;
    }
    if (foreground == null) return null;

    final reply = ReceivePort();
    final answers = StreamIterator<dynamic>(reply);
    try {
      foreground.send(reply.sendPort);
      // A live app acknowledges straight away. A stale registration (the app
      // isolate is gone but the process lives on) never does.
      final bool acked;
      try {
        acked = await answers.moveNext().timeout(ackTimeout);
      } on TimeoutException {
        IsolateNameServer.removePortNameMapping(foregroundPortName);
        return null;
      }
      if (!acked || answers.current != _ack) return null;

      // The app is syncing. Report its outcome; if it runs past the budget,
      // ask WorkManager to retry rather than starting a second sync here.
      try {
        final done = await answers.moveNext().timeout(resultTimeout);
        return done && answers.current == true;
      } on TimeoutException {
        return false;
      }
    } catch (_) {
      return null;
    } finally {
      await answers.cancel();
      reply.close();
    }
  }
}

/// Returned by [OfflineSyncWorker.attachForeground].
class ForegroundSyncHandle {
  ForegroundSyncHandle._(this._port);

  final ReceivePort _port;
  bool _detached = false;

  /// Whether this handle is still attached.
  bool get isAttached => !_detached;

  /// Stops taking background handoffs.
  void detach() {
    if (_detached) return;
    _detached = true;
    final registered = IsolateNameServer.lookupPortByName(
        OfflineSyncWorker.foregroundPortName);
    if (registered == _port.sendPort) {
      IsolateNameServer.removePortNameMapping(
          OfflineSyncWorker.foregroundPortName);
    }
    _port.close();
  }
}
