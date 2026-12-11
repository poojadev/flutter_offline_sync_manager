import 'dart:io';

import 'package:flutter_offline_sync_manager/flutter_offline_sync_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  sqfliteFfiInit();

  SyncTask task(String id) => SyncTask(
        entityType: 'note',
        entityId: id,
        operation: SyncOperation.update,
        payload: {'id': id},
      );

  test('queue survives closing and reopening the database file', () async {
    final dir = await Directory.systemTemp.createTemp('sqlite_store');
    final path = '${dir.path}/queue.db';
    var store =
        SqliteSyncStore(databaseFactory: databaseFactoryFfi, path: path);
    await store.saveTask(task('a'));
    await store.close();

    store = SqliteSyncStore(databaseFactory: databaseFactoryFfi, path: path);
    expect((await store.getAllTasks()).single.entityId, 'a');
    await store.close();
    await dir.delete(recursive: true);
  });

  test('fromDatabase shares an app database and leaves it open', () async {
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    await db.execute('CREATE TABLE app_notes (id TEXT)');
    final store = SqliteSyncStore.fromDatabase(db, tableName: 'my_queue');
    await store.saveTask(task('a'));
    await store.close();

    expect(db.isOpen, isTrue);
    final rows = await db.query('my_queue');
    expect(rows.single['entity_id'], 'a');
    await db.close();
  });

  test('separate tables keep separate queues', () async {
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    final alice = SqliteSyncStore.fromDatabase(db, tableName: 'queue_alice');
    final bob = SqliteSyncStore.fromDatabase(db, tableName: 'queue_bob');
    await alice.saveTask(task('a'));
    expect(await bob.getAllTasks(), isEmpty);
    await db.close();
  });

  test('rejects unsafe table names', () {
    expect(
      () => SqliteSyncStore(
          databaseFactory: databaseFactoryFfi, tableName: 'x; DROP TABLE y'),
      throwsArgumentError,
    );
  });

  test('explains non-JSON payloads clearly', () async {
    final store = SqliteSyncStore(
        databaseFactory: databaseFactoryFfi, path: inMemoryDatabasePath);
    final bad = SyncTask(
      entityType: 'note',
      entityId: 'n1',
      operation: SyncOperation.update,
      payload: {'when': DateTime(2026)},
    );
    await expectLater(
      store.saveTask(bad),
      throwsA(isA<ArgumentError>()
          .having((e) => e.message, 'message', contains('ISO-8601'))),
    );
    await store.close();
  });
}
