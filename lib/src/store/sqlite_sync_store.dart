import 'dart:convert';

import 'package:sqflite_common/sqlite_api.dart';

import '../core/entity_ref.dart';
import '../core/sync_operation.dart';
import '../core/sync_priority.dart';
import '../core/sync_status.dart';
import '../core/sync_task.dart';
import '../dirty_tracking/dirty_state.dart';
import 'sync_store.dart';

/// SQLite-based implementation of [SyncStore].
///
/// Built on `sqflite_common`, so it works with whichever SQLite factory the
/// app already uses:
///
/// | Platform              | Factory                                         |
/// |-----------------------|-------------------------------------------------|
/// | Android, iOS, macOS   | `databaseFactory` from `package:sqflite`        |
/// | Windows, Linux, tests | `databaseFactoryFfi` from `sqflite_common_ffi`  |
/// | Web                   | `databaseFactoryFfiWeb` from `sqflite_common_ffi_web` |
///
/// ```dart
/// import 'package:sqflite/sqflite.dart' show databaseFactory;
///
/// final store = SqliteSyncStore(databaseFactory: databaseFactory);
/// await store.initialize();
/// ```
///
/// Use [SqliteSyncStore.fromDatabase] to keep the queue in a database the app
/// already has open; the table is created if it does not exist.
///
/// Payloads are stored as JSON, so they must contain only JSON values
/// (strings, numbers, booleans, null, lists and maps). Convert `DateTime`
/// values to ISO-8601 strings before enqueueing.
class SqliteSyncStore implements SyncStore {
  /// Default database file name.
  static const String defaultPath = 'offline_sync_manager.db';

  /// Default table name.
  static const String defaultTableName = 'sync_tasks';

  final DatabaseFactory? _factory;
  final String _path;

  /// Name of the table holding the queue.
  final String tableName;

  Database? _db;
  final bool _ownsDatabase;
  Future<void>? _opening;

  /// Creates a store that opens (or creates) its own database at [path].
  ///
  /// A relative [path] is resolved against the factory's databases
  /// directory. Use a different [path] or [tableName] per user account to
  /// keep queues separate.
  SqliteSyncStore({
    required DatabaseFactory databaseFactory,
    String path = defaultPath,
    this.tableName = defaultTableName,
  })  : _factory = databaseFactory,
        _path = path,
        _ownsDatabase = true {
    _checkTableName(tableName);
  }

  /// Creates a store on a database the app has already opened.
  ///
  /// [close] does not close a database passed in this way.
  SqliteSyncStore.fromDatabase(
    Database database, {
    this.tableName = defaultTableName,
  })  : _factory = null,
        _path = database.path,
        _db = database,
        _ownsDatabase = false {
    _checkTableName(tableName);
  }

  static void _checkTableName(String name) {
    if (!RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(name)) {
      throw ArgumentError.value(name, 'tableName',
          'must contain only letters, digits and underscores');
    }
  }

  /// Opens the database and creates the queue table if needed.
  ///
  /// Idempotent and safe to call more than once; other methods call it
  /// automatically.
  Future<void> initialize() {
    return _opening ??= _open();
  }

  Future<void> _open() async {
    final db = _db ??= await _factory!.openDatabase(_path);
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $tableName (
        task_id TEXT PRIMARY KEY NOT NULL,
        entity_type TEXT NOT NULL,
        entity_id TEXT NOT NULL,
        operation TEXT NOT NULL,
        status TEXT NOT NULL,
        priority TEXT NOT NULL,
        retry_count INTEGER NOT NULL,
        revision INTEGER NOT NULL,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL,
        next_attempt_at INTEGER,
        last_error TEXT,
        payload TEXT NOT NULL,
        dirty_state TEXT,
        depends_on TEXT NOT NULL
      )''');
    await db.execute('CREATE INDEX IF NOT EXISTS ${tableName}_status_idx '
        'ON $tableName (status, created_at)');
    await db.execute('CREATE INDEX IF NOT EXISTS ${tableName}_entity_idx '
        'ON $tableName (entity_type, entity_id)');
  }

  Future<Database> get _database async {
    await initialize();
    return _db!;
  }

  /// Closes the database if this store opened it.
  Future<void> close() async {
    final db = _db;
    if (db != null && _ownsDatabase) {
      await db.close();
      _db = null;
      _opening = null;
    }
  }

  @override
  Future<void> saveTask(SyncTask task) async {
    final db = await _database;
    await db.insert(tableName, _toRow(task),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  @override
  Future<void> updateTask(SyncTask task) => saveTask(task);

  @override
  Future<SyncTask?> getTask(String taskId) async {
    final db = await _database;
    final rows = await db.query(tableName,
        where: 'task_id = ?', whereArgs: [taskId], limit: 1);
    return rows.isEmpty ? null : _fromRow(rows.first);
  }

  @override
  Future<List<SyncTask>> getAllTasks() async {
    final db = await _database;
    final rows = await db.query(tableName, orderBy: 'created_at, task_id');
    return rows.map(_fromRow).toList();
  }

  @override
  Future<void> deleteTask(String taskId) async {
    final db = await _database;
    await db.delete(tableName, where: 'task_id = ?', whereArgs: [taskId]);
  }

  @override
  Future<List<SyncTask>> getPendingTasks(int limit) async {
    final db = await _database;
    final rows = await db.query(
      tableName,
      where: 'status IN (?, ?, ?)',
      whereArgs: [
        SyncStatus.pending.name,
        SyncStatus.failed.name,
        SyncStatus.syncing.name,
      ],
      orderBy: 'created_at, task_id',
      limit: limit,
    );
    return rows.map(_fromRow).toList();
  }

  @override
  Future<void> markSyncing(String taskId) =>
      _setStatus(taskId, SyncStatus.syncing);

  @override
  Future<void> markSynced(String taskId) =>
      _setStatus(taskId, SyncStatus.synced);

  @override
  Future<void> markFailed(String taskId, String error) async {
    final db = await _database;
    await db.rawUpdate(
      'UPDATE $tableName SET status = ?, retry_count = retry_count + 1, '
      'last_error = ?, updated_at = ? WHERE task_id = ?',
      [
        SyncStatus.failed.name,
        error,
        DateTime.now().microsecondsSinceEpoch,
        taskId,
      ],
    );
  }

  Future<void> _setStatus(String taskId, SyncStatus status) async {
    final db = await _database;
    await db.update(
      tableName,
      {
        'status': status.name,
        'updated_at': DateTime.now().microsecondsSinceEpoch,
      },
      where: 'task_id = ?',
      whereArgs: [taskId],
    );
  }

  Map<String, Object?> _toRow(SyncTask task) {
    final String payload;
    try {
      payload = jsonEncode(task.payload);
    } on JsonUnsupportedObjectError catch (e) {
      throw ArgumentError(
        'SqliteSyncStore stores payloads as JSON, but the payload of '
        '${task.taskId} contains a non-JSON value '
        '(${e.unsupportedObject.runtimeType}). Convert it first, for example '
        'DateTime to an ISO-8601 string.',
      );
    }
    return {
      'task_id': task.taskId,
      'entity_type': task.entityType,
      'entity_id': task.entityId,
      'operation': task.operation.name,
      'status': task.status.name,
      'priority': task.priority.name,
      'retry_count': task.retryCount,
      'revision': task.revision,
      'created_at': task.createdAt.microsecondsSinceEpoch,
      'updated_at': task.updatedAt.microsecondsSinceEpoch,
      'next_attempt_at': task.nextAttemptAt?.microsecondsSinceEpoch,
      'last_error': task.lastError,
      'payload': payload,
      'dirty_state':
          task.dirtyState == null ? null : jsonEncode(task.dirtyState!.toMap()),
      'depends_on': jsonEncode(task.dependsOn.map((d) => d.toMap()).toList()),
    };
  }

  SyncTask _fromRow(Map<String, Object?> row) {
    DateTime time(Object? micros) =>
        DateTime.fromMicrosecondsSinceEpoch(micros! as int);
    final dirty = row['dirty_state'] as String?;

    return SyncTask(
      entityType: row['entity_type']! as String,
      entityId: row['entity_id']! as String,
      operation: SyncOperation.values.byName(row['operation']! as String),
      payload: Map<String, dynamic>.from(
          jsonDecode(row['payload']! as String) as Map),
      status: SyncStatus.values.byName(row['status']! as String),
      retryCount: row['retry_count']! as int,
      createdAt: time(row['created_at']),
      updatedAt: time(row['updated_at']),
      lastError: row['last_error'] as String?,
      dirtyState: dirty == null
          ? null
          : DirtyState.fromMap(
              Map<String, dynamic>.from(jsonDecode(dirty) as Map)),
      priority: SyncPriority.values.firstWhere(
        (p) => p.name == row['priority'],
        orElse: () => SyncPriority.normal,
      ),
      dependsOn: (jsonDecode(row['depends_on']! as String) as List)
          .map((e) => EntityRef.fromMap(e as Map))
          .toList(),
      revision: row['revision']! as int,
      nextAttemptAt:
          row['next_attempt_at'] == null ? null : time(row['next_attempt_at']),
    );
  }
}
