import 'dart:io';

import 'package:flutter_offline_sync_manager/flutter_offline_sync_manager.dart';
import 'package:flutter_offline_sync_manager/testing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Every [SyncStore] must pass the same contract, so the manager behaves
/// identically whichever storage the app picks.
class StoreHarness {
  final String name;
  final Future<SyncStore> Function() open;
  final Future<void> Function() teardown;
  StoreHarness(this.name, this.open, this.teardown);
}

SyncTask task(
  String id, {
  int minute = 0,
  SyncStatus status = SyncStatus.pending,
  SyncOperation op = SyncOperation.update,
}) =>
    SyncTask(
      entityType: 'note',
      entityId: id,
      operation: op,
      payload: {
        'id': id,
        'tags': ['a', 'b'],
        'meta': {'n': 1, 'ok': true, 'none': null},
      },
      status: status,
      createdAt: DateTime(2026, 1, 1, 0, minute),
      updatedAt: DateTime(2026, 1, 1, 0, minute, 30),
      priority: SyncPriority.high,
      dependsOn: const [EntityRef('post', 'p1')],
      revision: 2,
      retryCount: 1,
      lastError: 'boom',
      nextAttemptAt: DateTime(2026, 1, 2, 3, 4, 5, 6, 7),
      dirtyState: DirtyState(
        entityType: 'note',
        entityId: id,
        dirtyFields: {
          'title':
              DirtyField(fieldPath: 'title', updatedAt: DateTime(2026, 1, 1)),
        },
        updatedAt: DateTime(2026, 1, 1),
      ),
    );

void main() {
  sqfliteFfiInit();
  late Directory dir;

  final harnesses = <StoreHarness>[
    StoreHarness(
        'InMemorySyncStore', () async => InMemorySyncStore(), () async {}),
    StoreHarness('HiveSyncStore', () async {
      dir = await Directory.systemTemp.createTemp('contract_hive');
      Hive.init(dir.path);
      final store = HiveSyncStore(boxName: 'contract');
      await store.initialize();
      return store;
    }, () async {
      await Hive.close();
      await dir.delete(recursive: true);
    }),
    StoreHarness('SqliteSyncStore', () async {
      final store = SqliteSyncStore(
          databaseFactory: databaseFactoryFfi, path: inMemoryDatabasePath);
      await store.initialize();
      return store;
    }, () async {}),
  ];

  for (final h in harnesses) {
    group('${h.name} contract', () {
      late SyncStore store;
      setUp(() async => store = await h.open());
      tearDown(() async {
        if (store is SqliteSyncStore) await (store as SqliteSyncStore).close();
        await h.teardown();
      });

      test('round-trips every field', () async {
        final original = task('a');
        await store.saveTask(original);
        final read = (await store.getTask(original.taskId))!;
        expect(read.taskId, original.taskId);
        expect(read.operation, original.operation);
        expect(read.payload, original.payload);
        expect(read.status, original.status);
        expect(read.retryCount, 1);
        expect(read.createdAt, original.createdAt);
        expect(read.updatedAt, original.updatedAt);
        expect(read.lastError, 'boom');
        expect(read.priority, SyncPriority.high);
        expect(read.dependsOn, const [EntityRef('post', 'p1')]);
        expect(read.revision, 2);
        expect(read.nextAttemptAt, original.nextAttemptAt);
        expect(read.dirtyState!.dirtyFieldPaths, ['title']);
      });

      test('saving the same task id overwrites', () async {
        await store.saveTask(task('a'));
        await store.saveTask(task('a').copyWith(payload: {'v': 2}));
        final all = await store.getAllTasks();
        expect(all, hasLength(1));
        expect(all.single.payload, {'v': 2});
      });

      test('getTask returns null and deleteTask is a no-op for missing ids',
          () async {
        expect(await store.getTask('missing'), isNull);
        await store.deleteTask('missing');
      });

      test('deleteTask removes the task', () async {
        await store.saveTask(task('a'));
        await store.deleteTask(task('a').taskId);
        expect(await store.getAllTasks(), isEmpty);
      });

      test('getPendingTasks filters, sorts oldest first, then limits',
          () async {
        await store.saveTask(task('late', minute: 30));
        await store
            .saveTask(task('done', minute: 0, status: SyncStatus.synced));
        await store
            .saveTask(task('dead', minute: 1, status: SyncStatus.deadLetter));
        await store
            .saveTask(task('early', minute: 5, status: SyncStatus.failed));
        await store
            .saveTask(task('mid', minute: 10, status: SyncStatus.syncing));
        final ids = (await store.getPendingTasks(2)).map((t) => t.entityId);
        expect(ids, ['early', 'mid']);
      });

      test('mark* helpers update status and retry count', () async {
        final id = task('a').taskId;
        await store.saveTask(task('a'));
        await store.markSyncing(id);
        expect((await store.getTask(id))!.status, SyncStatus.syncing);
        await store.markFailed(id, 'nope');
        final failed = (await store.getTask(id))!;
        expect(failed.status, SyncStatus.failed);
        expect(failed.retryCount, 2);
        expect(failed.lastError, 'nope');
        await store.markSynced(id);
        expect((await store.getTask(id))!.status, SyncStatus.synced);
      });

      test('returned tasks are detached copies', () async {
        await store.saveTask(task('a'));
        final copy = (await store.getTask(task('a').taskId))!;
        copy.status = SyncStatus.deadLetter;
        copy.payload['id'] = 'changed';
        final again = (await store.getTask(task('a').taskId))!;
        expect(again.status, SyncStatus.pending);
        expect(again.payload['id'], 'a');
      });

      test('drives a full sync through the manager', () async {
        final adapter = FakeSyncAdapter();
        final manager = OfflineSyncManager(store: store, adapter: adapter);
        await manager.enqueue(
            entityType: 'note',
            entityId: 'n1',
            operation: SyncOperation.create,
            payload: {'title': 'a'});
        await manager.enqueue(
            entityType: 'note',
            entityId: 'n1',
            operation: SyncOperation.update,
            payload: {'body': 'b'});
        adapter.failNext(1);
        expect((await manager.sync()).failed, 1);
        expect((await store.getAllTasks()).single.status, SyncStatus.failed);
        expect((await manager.sync(force: true)).succeeded, 1);
        expect(adapter.sentTasks.last.payload, {'title': 'a', 'body': 'b'});
        expect(await store.getAllTasks(), isEmpty);
        manager.dispose();
      });
    });
  }
}
