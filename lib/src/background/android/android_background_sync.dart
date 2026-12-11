import 'package:workmanager/workmanager.dart';

import '../background_sync_config.dart';
import '../background_sync_controller.dart';
import '../offline_sync_worker.dart';

/// The WorkManager calls the Android controller needs. Kept behind an
/// interface so registration logic can be tested without a device.
abstract class AndroidWorkScheduler {
  /// Initializes WorkManager with the app's top-level [dispatcher].
  Future<void> initialize(Function dispatcher);

  /// Registers (or updates) periodic work.
  Future<void> registerPeriodic(
    String uniqueName, {
    required Duration frequency,
    required Duration initialDelay,
    required Constraints constraints,
  });

  /// Registers one-off work, keeping an already pending request.
  Future<void> registerOneOff(
    String uniqueName, {
    required Constraints constraints,
    required Duration initialDelay,
  });

  /// Cancels work by its unique name.
  Future<void> cancel(String uniqueName);
}

/// [AndroidWorkScheduler] backed by the `workmanager` plugin.
class WorkmanagerScheduler implements AndroidWorkScheduler {
  /// Creates a [WorkmanagerScheduler].
  const WorkmanagerScheduler();

  @override
  Future<void> initialize(Function dispatcher) =>
      Workmanager().initialize(dispatcher);

  @override
  Future<void> registerPeriodic(
    String uniqueName, {
    required Duration frequency,
    required Duration initialDelay,
    required Constraints constraints,
  }) =>
      Workmanager().registerPeriodicTask(
        uniqueName,
        uniqueName,
        frequency: frequency,
        initialDelay: initialDelay,
        constraints: constraints,
        // Update in place: keeps the schedule and does not kill a running
        // worker, unlike cancel + register.
        existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
        backoffPolicy: BackoffPolicy.exponential,
        backoffPolicyDelay: const Duration(seconds: 30),
      );

  @override
  Future<void> registerOneOff(
    String uniqueName, {
    required Constraints constraints,
    required Duration initialDelay,
  }) =>
      Workmanager().registerOneOffTask(
        uniqueName,
        uniqueName,
        constraints: constraints,
        initialDelay: initialDelay,
        existingWorkPolicy: ExistingWorkPolicy.keep,
        backoffPolicy: BackoffPolicy.exponential,
        backoffPolicyDelay: const Duration(seconds: 30),
      );

  @override
  Future<void> cancel(String uniqueName) =>
      Workmanager().cancelByUniqueName(uniqueName);
}

/// Android background sync using WorkManager.
///
/// Registers a periodic job (Android enforces at least 15 minutes) and can
/// queue a one-off job that runs as soon as the constraints are met, for
/// example when the network comes back, even if the app has been closed.
///
/// Both jobs run the app's [dispatcher], a top-level function that calls
/// [OfflineSyncWorker.handle].
class AndroidBackgroundSyncController implements BackgroundSyncController {
  /// Android's minimum period for periodic work.
  static const Duration minimumPeriod = Duration(minutes: 15);

  final BackgroundSyncConfig _config;
  final Function? _dispatcher;
  final AndroidWorkScheduler _scheduler;
  bool _initialized = false;
  bool _registered = false;

  /// Creates an [AndroidBackgroundSyncController].
  ///
  /// [dispatcher] must be a top-level or static function annotated with
  /// `@pragma('vm:entry-point')`. Without it nothing is registered.
  AndroidBackgroundSyncController({
    required BackgroundSyncConfig config,
    Function? dispatcher,
    AndroidWorkScheduler scheduler = const WorkmanagerScheduler(),
  })  : _config = config,
        _dispatcher = dispatcher,
        _scheduler = scheduler;

  /// WorkManager constraints derived from the config.
  Constraints get constraints => Constraints(
        networkType: _config.requiresNetwork
            ? NetworkType.connected
            : NetworkType.notRequired,
        requiresCharging: _config.requiresCharging,
        requiresBatteryNotLow: !_config.allowLowBattery,
      );

  /// The period actually registered (never below [minimumPeriod]).
  Duration get period =>
      _config.minInterval < minimumPeriod ? minimumPeriod : _config.minInterval;

  /// Fails an assert in debug builds when no dispatcher was given, so the
  /// misconfiguration is not silent. Release builds skip registration.
  bool _checkDispatcher() {
    if (_dispatcher == null) {
      assert(
        false,
        'Android background sync needs a dispatcher. Pass a top-level '
        '@pragma(\'vm:entry-point\') function that calls '
        'OfflineSyncWorker.handle(...) as BackgroundSyncManager(androidDispatcher: ...).',
      );
      return false;
    }
    return true;
  }

  Future<void> _ensureInitialized() async {
    if (_initialized) return;
    await _scheduler.initialize(_dispatcher!);
    _initialized = true;
  }

  @override
  Future<void> register() async {
    if (!_config.enabled || !_checkDispatcher()) return;
    try {
      await _ensureInitialized();
      await _scheduler.registerPeriodic(
        OfflineSyncWorker.periodicTaskName,
        frequency: period,
        initialDelay: period,
        constraints: constraints,
      );
      _registered = true;
    } catch (_) {
      // Background sync is best-effort; the app keeps working without it.
      _registered = false;
    }
  }

  /// Queues a one-off sync that WorkManager runs once the constraints hold,
  /// such as when the device is back online. Repeated calls while one is
  /// pending are ignored. Returns whether the request was accepted.
  Future<bool> requestOneOffSync({Duration delay = Duration.zero}) async {
    if (!_config.enabled || !_checkDispatcher()) return false;
    try {
      await _ensureInitialized();
      await _scheduler.registerOneOff(
        OfflineSyncWorker.oneOffTaskName,
        constraints: constraints,
        initialDelay: delay,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> unregister() async {
    try {
      await _scheduler.cancel(OfflineSyncWorker.periodicTaskName);
      await _scheduler.cancel(OfflineSyncWorker.oneOffTaskName);
    } catch (_) {
      // Best-effort.
    }
    _registered = false;
  }

  @override
  Future<bool> isRegistered() async => _registered;
}
