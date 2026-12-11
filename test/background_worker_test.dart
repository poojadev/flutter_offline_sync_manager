import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter_offline_sync_manager/flutter_offline_sync_manager.dart';
import 'package:flutter_offline_sync_manager/src/background/android/android_background_sync.dart';
import 'package:flutter_offline_sync_manager/testing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:workmanager/workmanager.dart';

const _periodic = OfflineSyncWorker.periodicTaskName;

Future<OfflineSyncManager> _managerWithOneTask(
  InMemorySyncStore store,
  FakeSyncAdapter adapter, {
  bool online = true,
}) async {
  final manager = OfflineSyncManager(
    store: store,
    adapter: adapter,
    connectivityService: FakeConnectivityService(online: online),
  );
  await manager.enqueue(
    entityType: 'note',
    entityId: '1',
    operation: SyncOperation.create,
    payload: const {'title': 'hello'},
  );
  return manager;
}

void dispatcher() {}

class _RecordingScheduler implements AndroidWorkScheduler {
  final List<String> calls = [];
  Duration? frequency;
  Constraints? constraints;
  bool fail = false;

  @override
  Future<void> initialize(Function dispatcher) async {
    if (fail) throw StateError('no plugin');
    calls.add('initialize');
  }

  @override
  Future<void> registerPeriodic(
    String uniqueName, {
    required Duration frequency,
    required Duration initialDelay,
    required Constraints constraints,
  }) async {
    calls.add('periodic:$uniqueName');
    this.frequency = frequency;
    this.constraints = constraints;
  }

  @override
  Future<void> registerOneOff(
    String uniqueName, {
    required Constraints constraints,
    required Duration initialDelay,
  }) async {
    calls.add('oneOff:$uniqueName');
    this.constraints = constraints;
  }

  @override
  Future<void> cancel(String uniqueName) async =>
      calls.add('cancel:$uniqueName');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    IsolateNameServer.removePortNameMapping(
        OfflineSyncWorker.foregroundPortName);
  });

  group('OfflineSyncWorker.run', () {
    test('syncs the queue and reports success', () async {
      final store = InMemorySyncStore();
      final adapter = FakeSyncAdapter();
      var finished = false;

      final ok = await OfflineSyncWorker.run(
        _periodic,
        () => _managerWithOneTask(store, adapter),
        onFinished: () async => finished = true,
      );

      expect(ok, isTrue);
      expect(adapter.sentTaskIds, ['note_1_create']);
      // Confirmed tasks are removed from the queue.
      expect(await store.getAllTasks(), isEmpty);
      expect(finished, isTrue);
    });

    test('one-off task runs the same sync', () async {
      final adapter = FakeSyncAdapter();
      final ok = await OfflineSyncWorker.run(
        OfflineSyncWorker.oneOffTaskName,
        () => _managerWithOneTask(InMemorySyncStore(), adapter),
      );
      expect(ok, isTrue);
      expect(adapter.sentTaskIds, hasLength(1));
    });

    test('asks WorkManager to retry when offline', () async {
      final adapter = FakeSyncAdapter();
      final ok = await OfflineSyncWorker.run(
        _periodic,
        () => _managerWithOneTask(InMemorySyncStore(), adapter, online: false),
      );
      expect(ok, isFalse);
      expect(adapter.batches, isEmpty);
    });

    test('asks WorkManager to retry when the manager cannot be built',
        () async {
      var finished = false;
      final ok = await OfflineSyncWorker.run(
        _periodic,
        () async => throw StateError('db locked'),
        onFinished: () async => finished = true,
      );
      expect(ok, isFalse);
      expect(finished, isTrue);
    });

    test('gives up after the timeout and leaves tasks pending', () async {
      final store = InMemorySyncStore();
      final adapter = FakeSyncAdapter()..latency = const Duration(seconds: 1);
      final ok = await OfflineSyncWorker.run(
        _periodic,
        () => _managerWithOneTask(store, adapter),
        timeout: const Duration(milliseconds: 50),
      );
      expect(ok, isFalse);
      expect(
          (await store.getAllTasks()).single.status, isNot(SyncStatus.synced));
    });

    test('passes unknown tasks to onOtherTask, or completes them', () async {
      Future<OfflineSyncManager> never() => fail('must not build a manager');

      expect(await OfflineSyncWorker.run('app_task', never), isTrue);

      String? seen;
      final ok = await OfflineSyncWorker.run(
        'app_task',
        never,
        inputData: const {'k': 1},
        onOtherTask: (name, input) async {
          seen = '$name:${input!['k']}';
          return false;
        },
      );
      expect(ok, isFalse);
      expect(seen, 'app_task:1');
    });
  });

  group('foreground handoff', () {
    test('a running app syncs instead of the background isolate', () async {
      final store = InMemorySyncStore();
      final adapter = FakeSyncAdapter();
      final appManager = await _managerWithOneTask(store, adapter);
      final handle = OfflineSyncWorker.attachForeground(appManager);
      addTearDown(handle.detach);

      final ok = await OfflineSyncWorker.run(
        _periodic,
        () => fail('background must not open the store'),
      );

      expect(ok, isTrue);
      expect(adapter.sentTaskIds, ['note_1_create']);
      appManager.dispose();
    });

    test('after detach the background isolate syncs itself', () async {
      final appManager =
          await _managerWithOneTask(InMemorySyncStore(), FakeSyncAdapter());
      OfflineSyncWorker.attachForeground(appManager).detach();

      var built = false;
      final ok = await OfflineSyncWorker.run(_periodic, () {
        built = true;
        return _managerWithOneTask(InMemorySyncStore(), FakeSyncAdapter());
      });

      expect(ok, isTrue);
      expect(built, isTrue);
      appManager.dispose();
    });

    test('a stale registration is dropped and sync runs locally', () async {
      // A port nobody answers: the app isolate died but the name remained.
      final silent = ReceivePort();
      addTearDown(silent.close);
      IsolateNameServer.registerPortWithName(
          silent.sendPort, OfflineSyncWorker.foregroundPortName);

      final adapter = FakeSyncAdapter();
      final ok = await OfflineSyncWorker.run(
        _periodic,
        () => _managerWithOneTask(InMemorySyncStore(), adapter),
        handoffTimeout: const Duration(milliseconds: 50),
      );

      expect(ok, isTrue);
      expect(adapter.sentTaskIds, hasLength(1));
      expect(
          IsolateNameServer.lookupPortByName(
              OfflineSyncWorker.foregroundPortName),
          isNull);
    });
  });

  group('AndroidBackgroundSyncController', () {
    test('registers periodic work with a 15 minute floor and constraints',
        () async {
      final scheduler = _RecordingScheduler();
      final controller = AndroidBackgroundSyncController(
        config: BackgroundSyncConfig.enabled(
          minInterval: const Duration(minutes: 5),
          requiresCharging: true,
        ),
        dispatcher: dispatcher,
        scheduler: scheduler,
      );

      await controller.register();
      await controller.register();

      expect(scheduler.calls,
          ['initialize', 'periodic:$_periodic', 'periodic:$_periodic']);
      expect(scheduler.frequency, const Duration(minutes: 15));
      expect(scheduler.constraints!.networkType, NetworkType.connected);
      expect(scheduler.constraints!.requiresCharging, isTrue);
      expect(await controller.isRegistered(), isTrue);
    });

    test('keeps longer intervals and can drop the network constraint',
        () async {
      final scheduler = _RecordingScheduler();
      await AndroidBackgroundSyncController(
        config: BackgroundSyncConfig.enabled(
          minInterval: const Duration(hours: 2),
          requiresNetwork: false,
        ),
        dispatcher: dispatcher,
        scheduler: scheduler,
      ).register();

      expect(scheduler.frequency, const Duration(hours: 2));
      expect(scheduler.constraints!.networkType, NetworkType.notRequired);
    });

    test('one-off sync and unregister', () async {
      final scheduler = _RecordingScheduler();
      final controller = AndroidBackgroundSyncController(
        config: BackgroundSyncConfig.enabled(),
        dispatcher: dispatcher,
        scheduler: scheduler,
      );

      expect(await controller.requestOneOffSync(), isTrue);
      await controller.unregister();

      expect(scheduler.calls, [
        'initialize',
        'oneOff:${OfflineSyncWorker.oneOffTaskName}',
        'cancel:$_periodic',
        'cancel:${OfflineSyncWorker.oneOffTaskName}',
      ]);
      expect(await controller.isRegistered(), isFalse);
    });

    test('does nothing when disabled', () async {
      final scheduler = _RecordingScheduler();
      final controller = AndroidBackgroundSyncController(
        config: const BackgroundSyncConfig(),
        dispatcher: dispatcher,
        scheduler: scheduler,
      );
      await controller.register();
      expect(await controller.requestOneOffSync(), isFalse);
      expect(scheduler.calls, isEmpty);
    });

    test('a missing dispatcher fails loudly in debug builds', () async {
      final controller = AndroidBackgroundSyncController(
        config: BackgroundSyncConfig.enabled(),
        scheduler: _RecordingScheduler(),
      );
      expect(controller.register(), throwsA(isA<AssertionError>()));
    });

    test('plugin errors are swallowed (best-effort)', () async {
      final scheduler = _RecordingScheduler()..fail = true;
      final controller = AndroidBackgroundSyncController(
        config: BackgroundSyncConfig.enabled(),
        dispatcher: dispatcher,
        scheduler: scheduler,
      );
      await controller.register();
      expect(await controller.isRegistered(), isFalse);
      expect(await controller.requestOneOffSync(), isFalse);
    });
  });
}
