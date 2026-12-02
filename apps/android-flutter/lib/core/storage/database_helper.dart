import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show min;
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import '../protocol/event_model.dart';

/// Current schema version. See docs/MIGRATIONS.md.
///   v1 (<= 1.1.3): events, outbox, operations, personal_profile, peers (unused)
///   v2 (1.2.0):    peers gains identity_public_key / authorized_at_utc / revoked /
///                  last_sync_utc / retry_count / next_retry_utc; idx_events_actor added.
///   v3 (1.2.1):    peers gains ble_address (last Bluetooth address the peer was seen at).
///   v4 (1.3.0):    gateway_sent (records already uploaded to / downloaded from the internet
///                  gateway) and kv (small key/value settings of the gateway).
const int databaseSchemaVersion = 4;

/// Sync priority of a record type: lower goes first. Text before photos; SOS and triage first.
int syncPriority(String eventType) => switch (eventType) {
      'SOS_CREATED' => 0,
      'PATIENT_CREATED' || 'TRIAGE_STATUS_CHANGED' || 'DIVERGENCE_RESOLVED' => 1,
      'PHOTO_ATTACHED' => 3,
      _ => 2,
    };

const String _prioritySql = "CASE event_type WHEN 'SOS_CREATED' THEN 0 "
    "WHEN 'PATIENT_CREATED' THEN 1 WHEN 'TRIAGE_STATUS_CHANGED' THEN 1 WHEN 'DIVERGENCE_RESOLVED' THEN 1 "
    "WHEN 'PHOTO_ATTACHED' THEN 3 ELSE 2 END";

/// Database Helper providing durable SQLite persistence with append-only immutable events,
/// outbox queuing, idempotent duplicate rejection, and strict isolation between
/// operational disaster records and personal health profile vaults.
class DatabaseHelper {
  static final DatabaseHelper _instance = DatabaseHelper._internal();
  factory DatabaseHelper() => _instance;
  DatabaseHelper._internal();

  Database? _database;
  String? _customPath;

  /// Independent database at [path] (dependency injection).
  DatabaseHelper.atPath(String path) {
    _customPath = path;
  }

  /// Constructor for dependency injection and isolated testing.
  DatabaseHelper.withDatabase(Database db) {
    _database = db;
  }

  /// Sets an explicit database path (useful for testing restarts and file persistence).
  void setDatabasePath(String? path) {
    _customPath = path;
  }

  /// Explicitly initializes or binds the database instance.
  Future<void> initDatabase({Database? customDb, String? dbPath}) async {
    if (customDb != null) {
      _database = customDb;
      return;
    }
    if (dbPath != null) {
      _customPath = dbPath;
    }
    await getDatabase();
  }

  /// Returns the open SQLite database handle, initializing tables if needed.
  Future<Database> getDatabase() async {
    if (_database != null && _database!.isOpen) {
      return _database!;
    }

    String path;
    if (_customPath != null) {
      path = _customPath!;
    } else {
      final dbFolder = (Platform.isWindows || Platform.isLinux || Platform.isMacOS)
          ? (await getApplicationSupportDirectory()).path
          : await getDatabasesPath();
      path = join(dbFolder, 'peerscribe_tactical.db');
    }

    _database = await openDatabase(
      path,
      version: databaseSchemaVersion,
      onConfigure: _onConfigure,
      onCreate: _onCreate,
      onUpgrade: _onUpgrade,
    );
    return _database!;
  }

  static Future<void> _onConfigure(Database db) async {
    // PS-036: SQLite ignores FOREIGN KEY clauses unless this is enabled per connection.
    await db.execute('PRAGMA foreign_keys = ON');
    // Write-ahead logging: readers don't block the writer, and a crash mid-write leaves the
    // last committed transaction intact. rawQuery because the pragma returns a row.
    await db.rawQuery('PRAGMA journal_mode = WAL');
  }

  static Future<void> _onCreate(Database db, int version) async {
    await _createV1(db);
    await _migrateV1toV2(db);
    await _migrateV2toV3(db);
    await _migrateV3toV4(db);
  }

  static Future<void> _onUpgrade(Database db, int oldVersion, int newVersion) async {
    if (oldVersion < 2) await _migrateV1toV2(db);
    if (oldVersion < 3) await _migrateV2toV3(db);
    if (oldVersion < 4) await _migrateV3toV4(db);
  }

  static Future<void> _migrateV3toV4(Database db) async {
    await db.execute('CREATE TABLE IF NOT EXISTS gateway_sent (event_id TEXT PRIMARY KEY NOT NULL, sent_at_utc TEXT NOT NULL)');
    await db.execute('CREATE TABLE IF NOT EXISTS kv (k TEXT PRIMARY KEY NOT NULL, v TEXT)');
  }

  static Future<void> _migrateV2toV3(Database db) async {
    final cols = (await db.rawQuery('PRAGMA table_info(peers)')).map((r) => r['name']).toSet();
    if (!cols.contains('ble_address')) await db.execute('ALTER TABLE peers ADD COLUMN ble_address TEXT');
  }

  static Future<void> _createV1(Database db) async {
    // 1. Immutable Event Log Table
    await db.execute('''
      CREATE TABLE IF NOT EXISTS events (
        event_id TEXT PRIMARY KEY NOT NULL,
        operation_id TEXT NOT NULL,
        entity_id TEXT NOT NULL,
        event_type TEXT NOT NULL,
        actor_id TEXT NOT NULL,
        actor_sequence INTEGER NOT NULL,
        lamport_timestamp INTEGER NOT NULL,
        occurred_at_utc TEXT NOT NULL,
        payload_json TEXT NOT NULL,
        raw_json TEXT NOT NULL
      )
    ''');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_events_entity ON events(entity_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_events_op ON events(operation_id)');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_events_occurred ON events(occurred_at_utc)');

    // 2. Persistent Outbox Queue (survives app restarts until acknowledged by peers)
    await db.execute('''
      CREATE TABLE IF NOT EXISTS outbox (
        event_id TEXT PRIMARY KEY NOT NULL,
        enqueued_at_utc TEXT NOT NULL,
        retry_count INTEGER DEFAULT 0,
        last_attempt_utc TEXT,
        status TEXT DEFAULT 'QUEUED',
        FOREIGN KEY(event_id) REFERENCES events(event_id) ON DELETE CASCADE
      )
    ''');

    // 3. Operational Metadata
    await db.execute('''
      CREATE TABLE IF NOT EXISTS operations (
        operation_id TEXT PRIMARY KEY NOT NULL,
        name TEXT NOT NULL,
        started_at_utc TEXT NOT NULL,
        status TEXT NOT NULL,
        metadata_json TEXT
      )
    ''');

    // 4. Encrypted Personal Vault Store (Strictly isolated from operational data)
    await db.execute('''
      CREATE TABLE IF NOT EXISTS personal_profile (
        profile_id TEXT PRIMARY KEY NOT NULL,
        encrypted_payload TEXT NOT NULL,
        iv_base64 TEXT NOT NULL,
        auth_tag_base64 TEXT,
        is_synthetic_demo INTEGER DEFAULT 0,
        updated_at_utc TEXT NOT NULL
      )
    ''');

    // 5. Mesh Peer Registry
    await db.execute('''
      CREATE TABLE IF NOT EXISTS peers (
        node_id TEXT PRIMARY KEY NOT NULL,
        device_name TEXT,
        address TEXT NOT NULL,
        port INTEGER NOT NULL,
        medium TEXT NOT NULL,
        pairing_status TEXT NOT NULL,
        session_id TEXT,
        session_token TEXT,
        session_key_base64 TEXT,
        last_seen_utc TEXT NOT NULL
      )
    ''');

    await db.insert(
      'operations',
      {
        'operation_id': 'OP_MOBILE_TACTICAL_01',
        'name': 'Disaster Response Mobile Squad',
        'started_at_utc': DateTime.now().toUtc().toIso8601String(),
        'status': 'ACTIVE',
        'metadata_json': '{}',
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  /// v1 -> v2: authorized-peer registry columns. Additive only; existing rows are kept.
  /// v1 never wrote to `peers`, but rows are preserved if present. Session secrets are never
  /// persisted in v2 (the legacy columns stay NULL).
  static Future<void> _migrateV1toV2(Database db) async {
    final cols = (await db.rawQuery('PRAGMA table_info(peers)')).map((r) => r['name']).toSet();
    Future<void> add(String name, String ddl) async {
      if (!cols.contains(name)) await db.execute('ALTER TABLE peers ADD COLUMN $ddl');
    }

    await add('identity_public_key', 'identity_public_key TEXT');
    await add('authorized_at_utc', 'authorized_at_utc TEXT');
    await add('revoked', 'revoked INTEGER NOT NULL DEFAULT 0');
    await add('last_sync_utc', 'last_sync_utc TEXT');
    await add('retry_count', 'retry_count INTEGER NOT NULL DEFAULT 0');
    await add('next_retry_utc', 'next_retry_utc TEXT');
    await db.execute('UPDATE peers SET session_id = NULL, session_token = NULL, session_key_base64 = NULL');
    await db.execute('CREATE INDEX IF NOT EXISTS idx_events_actor ON events(actor_id, actor_sequence)');
  }

  Future<int> getSchemaVersion() async {
    final db = await getDatabase();
    return db.getVersion();
  }

  Future<String> getJournalMode() async {
    final db = await getDatabase();
    final r = await db.rawQuery('PRAGMA journal_mode');
    return r.first.values.first.toString().toLowerCase();
  }

  /// Alias for insertEvent for clinical records.
  Future<bool> recordEvent(PeerScribeEvent event) => insertEvent(event);

  /// Calculates the next sequential sequence number for a local actor.
  Future<int> getNextActorSequence(String actorId) async {
    final db = await getDatabase();
    final res = await db.rawQuery(
      'SELECT MAX(actor_sequence) as max_seq FROM events WHERE actor_id = ?',
      [actorId],
    );
    final maxSeq = (res.first['max_seq'] as num?)?.toInt() ?? 0;
    return maxSeq + 1;
  }

  /// Returns the highest Lamport logical timestamp recorded so far (local or received).
  Future<int> getHighestLamportTimestamp() async {
    final db = await getDatabase();
    final res = await db.rawQuery('SELECT MAX(lamport_timestamp) as max_lamport FROM events');
    return (res.first['max_lamport'] as num?)?.toInt() ?? 0;
  }

  /// Vector clock of everything stored for an entity: actor_id -> highest actor_sequence.
  Future<Map<String, int>> getCausalContextForEntity(String entityId) async {
    final db = await getDatabase();
    final rows = await db.rawQuery(
      'SELECT actor_id, MAX(actor_sequence) AS s FROM events WHERE entity_id = ? GROUP BY actor_id',
      [entityId],
    );
    return {for (final r in rows) r['actor_id'] as String: (r['s'] as num).toInt()};
  }

  /// Retrieves events for a specific entity ID.
  Future<List<PeerScribeEvent>> getEventsForEntity(String entityId) => getEventsForPatient(entityId);

  /// Retrieves queued outbox events.
  Future<List<PeerScribeEvent>> getQueuedOutboxEvents() => getOutbox();

  /// Idempotent insert: returns false if the event_id already exists. The duplicate check and
  /// the insert happen in one transaction (INSERT OR IGNORE), so concurrent writers cannot
  /// race into a constraint exception.
  Future<bool> insertEvent(PeerScribeEvent event, {bool enqueue = true}) async {
    final ok = await _insertEvent(event, enqueue: enqueue);
    if (ok) _inserted.add(event);
    return ok;
  }

  /// Every newly stored record (created here or received). Drives "sync now" and the gateway.
  final _inserted = StreamController<PeerScribeEvent>.broadcast(sync: false);
  Stream<PeerScribeEvent> get inserted => _inserted.stream;

  Future<bool> _insertEvent(PeerScribeEvent event, {bool enqueue = true}) async {
    final db = await getDatabase();
    final rawJson = event.toJson();
    final payloadJson = json.encode(event.payload);

    return db.transaction((txn) async {
      final inserted = await txn.rawInsert(
        'INSERT OR IGNORE INTO events (event_id, operation_id, entity_id, event_type, actor_id, '
        'actor_sequence, lamport_timestamp, occurred_at_utc, payload_json, raw_json) '
        'VALUES (?,?,?,?,?,?,?,?,?,?)',
        [
          event.eventId,
          event.operationId,
          event.entityId,
          event.eventType,
          event.actorId,
          event.actorSequence,
          event.lamportTimestamp,
          event.occurredAtUtc,
          payloadJson,
          rawJson,
        ],
      );
      final changes = (await txn.rawQuery('SELECT changes() AS c')).first['c'] as int;
      if (inserted == 0 || changes == 0) return false;
      if (enqueue) {
        await txn.insert(
          'outbox',
          {
            'event_id': event.eventId,
            'enqueued_at_utc': DateTime.now().toUtc().toIso8601String(),
            'retry_count': 0,
            'last_attempt_utc': null,
            'status': 'QUEUED',
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
      return true;
    });
  }

  List<PeerScribeEvent> _decodeRows(List<Map<String, Object?>> rows) {
    final out = <PeerScribeEvent>[];
    for (final r in rows) {
      try {
        out.add(PeerScribeEvent.fromJson(r['raw_json'] as String));
      } catch (_) {
        // A corrupted row must not make every screen unreadable; it is skipped.
      }
    }
    return out;
  }

  /// Retrieves all persisted events ordered chronologically.
  Future<List<PeerScribeEvent>> getAllEvents() async {
    final db = await getDatabase();
    final rows = await db.query(
      'events',
      columns: ['raw_json'],
      orderBy: 'lamport_timestamp ASC, occurred_at_utc ASC',
    );
    return _decodeRows(rows);
  }

  Future<int> getEventCount() async {
    final db = await getDatabase();
    final r = await db.rawQuery('SELECT COUNT(*) AS c FROM events');
    return (r.first['c'] as num).toInt();
  }

  /// Retrieves a specific event by its event_id, or null if not found.
  Future<PeerScribeEvent?> getEventById(String eventId) async {
    final db = await getDatabase();
    final rows = await db.query(
      'events',
      columns: ['raw_json'],
      where: 'event_id = ?',
      whereArgs: [eventId],
      limit: 1,
    );
    final decoded = _decodeRows(rows);
    return decoded.isEmpty ? null : decoded.first;
  }

  Future<Set<String>> getExistingEventIds(Iterable<String> ids) async {
    final list = ids.toList();
    if (list.isEmpty) return {};
    final db = await getDatabase();
    final found = <String>{};
    for (var i = 0; i < list.length; i += 500) {
      final chunk = list.sublist(i, i + 500 > list.length ? list.length : i + 500);
      final rows = await db.query('events',
          columns: ['event_id'], where: 'event_id IN (${List.filled(chunk.length, '?').join(',')})', whereArgs: chunk);
      found.addAll(rows.map((r) => r['event_id'] as String));
    }
    return found;
  }

  /// Retrieves all events for a specific patient entity.
  Future<List<PeerScribeEvent>> getEventsForPatient(String patientId) async {
    final db = await getDatabase();
    final rows = await db.query(
      'events',
      columns: ['raw_json'],
      where: 'entity_id = ?',
      whereArgs: [patientId],
      orderBy: 'lamport_timestamp ASC, occurred_at_utc ASC',
    );
    return _decodeRows(rows);
  }

  /// Retrieves all currently queued events in the synchronization outbox.
  Future<List<PeerScribeEvent>> getOutbox() async {
    final db = await getDatabase();
    final rows = await db.rawQuery('''
      SELECT e.raw_json
      FROM outbox o
      INNER JOIN events e ON o.event_id = e.event_id
      ORDER BY o.enqueued_at_utc ASC, e.lamport_timestamp ASC
    ''');
    return _decodeRows(rows);
  }

  /// Returns the oldest queued events, bounded by count and serialized size (PS-018).
  /// A single event larger than [maxBytes] is still returned alone so it is not stuck forever;
  /// the receiver's own limit then decides.
  Future<List<PeerScribeEvent>> getOutboxPage({
    int limit = 200,
    int maxBytes = 1500000,
    Set<String> excludeEventIds = const {},
    String? excludeActorId,
  }) async {
    final db = await getDatabase();
    final rows = await db.rawQuery('''
      SELECT e.event_id, e.actor_id, e.raw_json
      FROM outbox o
      INNER JOIN events e ON o.event_id = e.event_id
      ORDER BY o.enqueued_at_utc ASC, e.lamport_timestamp ASC
    ''');
    final page = <PeerScribeEvent>[];
    var bytes = 0;
    for (final r in rows) {
      if (excludeEventIds.contains(r['event_id'])) continue;
      if (excludeActorId != null && r['actor_id'] == excludeActorId) continue;
      final raw = r['raw_json'] as String;
      final size = utf8.encode(raw).length;
      if (page.isNotEmpty && (bytes + size > maxBytes || page.length >= limit)) break;
      try {
        page.add(PeerScribeEvent.fromJson(raw));
        bytes += size;
      } catch (_) {}
      if (page.length >= limit) break;
    }
    return page;
  }

  // ---------------------------------------------------------------- anti-entropy (v1.3.0)

  /// Sequence numbers held per author phone (input for HaveSummary).
  Future<Map<String, List<int>>> getHeldSequences() async {
    final db = await getDatabase();
    final rows = await db.rawQuery('SELECT actor_id, actor_sequence FROM events');
    final out = <String, List<int>>{};
    for (final r in rows) {
      (out[r['actor_id'] as String] ??= <int>[]).add(r['actor_sequence'] as int);
    }
    return out;
  }

  /// One page of records the peer lacks according to [peerHas], text before photos (SOS and
  /// triage first). Returns the page and whether more such records remain.
  Future<(List<PeerScribeEvent>, bool)> getEventsPeerLacks(
    bool Function(String actor, int seq) peerHas, {
    int limit = 200,
    int maxBytes = 1500000,
    Set<String> excludeEventIds = const {},
  }) async {
    final db = await getDatabase();
    final rows = await db.rawQuery('SELECT event_id, actor_id, actor_sequence, length(raw_json) AS n FROM events '
        'ORDER BY $_prioritySql, lamport_timestamp ASC, actor_sequence ASC');
    final ids = <String>[];
    var bytes = 0;
    var more = false;
    for (final r in rows) {
      final id = r['event_id'] as String;
      if (excludeEventIds.contains(id) || peerHas(r['actor_id'] as String, r['actor_sequence'] as int)) continue;
      final size = (r['n'] as int?) ?? 0;
      if (ids.isNotEmpty && (ids.length >= limit || bytes + size > maxBytes)) {
        more = true;
        break;
      }
      ids.add(id);
      bytes += size;
    }
    return (await getEventsByIds(ids), more);
  }

  /// Events by id, in the given order (missing ids are skipped).
  Future<List<PeerScribeEvent>> getEventsByIds(List<String> ids) async {
    if (ids.isEmpty) return const [];
    final db = await getDatabase();
    final byId = <String, PeerScribeEvent>{};
    for (var i = 0; i < ids.length; i += 500) {
      final chunk = ids.sublist(i, min(i + 500, ids.length));
      final rows = await db.rawQuery(
          'SELECT event_id, raw_json FROM events WHERE event_id IN (${List.filled(chunk.length, '?').join(',')})', chunk);
      for (final e in _decodeRows(rows)) {
        byId[e.eventId] = e;
      }
    }
    return [for (final id in ids) if (byId[id] != null) byId[id]!];
  }

  /// Takes out of the outbox every record the peer is known to hold: it has been delivered.
  Future<int> acknowledgeHeldByPeer(bool Function(String actor, int seq) peerHas) async {
    final db = await getDatabase();
    final rows = await db.rawQuery(
        'SELECT o.event_id, e.actor_id, e.actor_sequence FROM outbox o INNER JOIN events e ON o.event_id = e.event_id');
    final held = [
      for (final r in rows)
        if (peerHas(r['actor_id'] as String, r['actor_sequence'] as int)) r['event_id'] as String,
    ];
    if (held.isNotEmpty) await acknowledgeOutboxEvents(held);
    return held.length;
  }

  // ---------------------------------------------------------------- internet gateway (v1.3.0)

  /// Records not yet uploaded to the internet gateway, text before photos.
  Future<List<PeerScribeEvent>> getGatewayPending({int limit = 200}) async {
    final db = await getDatabase();
    final rows = await db.rawQuery('SELECT e.event_id FROM events e LEFT JOIN gateway_sent g ON g.event_id = e.event_id '
        'WHERE g.event_id IS NULL ORDER BY $_prioritySql, e.lamport_timestamp ASC LIMIT ?', [limit]);
    return getEventsByIds([for (final r in rows) r['event_id'] as String]);
  }

  Future<int> getGatewayPendingCount() async {
    final db = await getDatabase();
    final rows = await db.rawQuery(
        'SELECT COUNT(*) AS c FROM events e LEFT JOIN gateway_sent g ON g.event_id = e.event_id WHERE g.event_id IS NULL');
    return rows.first['c'] as int;
  }

  Future<void> markGatewaySent(Iterable<String> eventIds) async {
    final db = await getDatabase();
    final now = DateTime.now().toUtc().toIso8601String();
    final batch = db.batch();
    for (final id in eventIds) {
      batch.insert('gateway_sent', {'event_id': id, 'sent_at_utc': now}, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    await batch.commit(noResult: true);
  }

  Future<String?> kvGet(String k) async {
    final db = await getDatabase();
    final rows = await db.query('kv', where: 'k = ?', whereArgs: [k]);
    return rows.isEmpty ? null : rows.first['v'] as String?;
  }

  Future<void> kvSet(String k, String? v) async {
    final db = await getDatabase();
    await db.insert('kv', {'k': k, 'v': v}, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// IDs of events still waiting to be delivered to any peer.
  Future<Set<String>> getOutboxEventIds() async {
    final db = await getDatabase();
    final rows = await db.query('outbox', columns: ['event_id']);
    return rows.map((r) => r['event_id'] as String).toSet();
  }

  /// Returns the count of events currently queued in the outbox without loading them into memory.
  Future<int> getOutboxCount() async {
    final db = await getDatabase();
    final rows = await db.rawQuery('SELECT COUNT(*) as cnt FROM outbox');
    if (rows.isNotEmpty) {
      return (rows.first['cnt'] as num?)?.toInt() ?? 0;
    }
    return 0;
  }

  /// Removes acknowledged events from the outbox after verified peer delivery.
  Future<void> acknowledgeOutboxEvents(List<String> eventIds) async {
    if (eventIds.isEmpty) return;
    final db = await getDatabase();
    for (var i = 0; i < eventIds.length; i += 500) {
      final chunk = eventIds.sublist(i, i + 500 > eventIds.length ? eventIds.length : i + 500);
      await db.delete(
        'outbox',
        where: 'event_id IN (${List.filled(chunk.length, '?').join(',')})',
        whereArgs: chunk,
      );
    }
  }

  /// Records an unsuccessful sync attempt without deleting queued events.
  Future<void> markOutboxAttemptFailed(List<String> eventIds, {String? reason}) async {
    if (eventIds.isEmpty) return;
    final db = await getDatabase();
    final now = DateTime.now().toUtc().toIso8601String();
    for (var i = 0; i < eventIds.length; i += 500) {
      final chunk = eventIds.sublist(i, i + 500 > eventIds.length ? eventIds.length : i + 500);
      await db.rawUpdate('''
        UPDATE outbox
        SET retry_count = retry_count + 1,
            last_attempt_utc = ?,
            status = 'RETRYING'
        WHERE event_id IN (${List.filled(chunk.length, '?').join(',')})
      ''', [now, ...chunk]);
    }
  }

  /// Retrieves the active disaster operation.
  Future<Map<String, dynamic>> getActiveOperation() async {
    final db = await getDatabase();
    final rows = await db.query(
      'operations',
      where: 'status = ?',
      whereArgs: ['ACTIVE'],
      limit: 1,
    );

    if (rows.isNotEmpty) {
      final r = rows.first;
      return {
        'operation_id': r['operation_id'],
        'name': r['name'],
        'started_at_utc': r['started_at_utc'],
        'status': r['status'],
      };
    }

    return {
      'operation_id': 'OP_MOBILE_TACTICAL_01',
      'name': 'Disaster Response Mobile Squad',
      'status': 'ACTIVE',
    };
  }

  /// Sets or updates the active operation.
  Future<void> setActiveOperation(Map<String, dynamic> op) async {
    final db = await getDatabase();
    await db.insert(
      'operations',
      {
        'operation_id': op['operation_id'] ?? 'OP_TACTICAL',
        'name': op['name'] ?? 'Disaster Field Operation',
        'started_at_utc': op['started_at_utc'] ?? DateTime.now().toUtc().toIso8601String(),
        'status': op['status'] ?? 'ACTIVE',
        'metadata_json': json.encode(op),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Wipes all operational records (events, outbox, operations).
  /// Strictly preserves the personal health profile vault.
  Future<void> wipeAllOperationalData() async {
    final db = await getDatabase();
    await db.transaction((txn) async {
      await txn.delete('outbox');
      await txn.delete('events');
      await txn.delete('gateway_sent');
      await txn.delete('operations');
    });
  }

  // ---------------------------------------------------------------------------
  // Personal Profile Vault Storage (Isolated from operational wipe)
  // ---------------------------------------------------------------------------

  /// Persists the encrypted personal profile record.
  Future<void> saveEncryptedProfile({
    required String encryptedPayload,
    required String ivBase64,
    String? authTagBase64,
    bool isSyntheticDemo = false,
  }) async {
    final db = await getDatabase();
    await db.insert(
      'personal_profile',
      {
        'profile_id': 'local_user',
        'encrypted_payload': encryptedPayload,
        'iv_base64': ivBase64,
        'auth_tag_base64': authTagBase64 ?? '',
        'is_synthetic_demo': isSyntheticDemo ? 1 : 0,
        'updated_at_utc': DateTime.now().toUtc().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Reads the encrypted personal profile record.
  Future<Map<String, dynamic>?> getEncryptedProfile() async {
    final db = await getDatabase();
    final rows = await db.query(
      'personal_profile',
      where: 'profile_id = ?',
      whereArgs: ['local_user'],
      limit: 1,
    );

    if (rows.isEmpty) return null;
    return Map<String, dynamic>.from(rows.first);
  }

  /// Deletes the personal profile vault record.
  Future<void> deleteProfile() async {
    final db = await getDatabase();
    await db.delete(
      'personal_profile',
      where: 'profile_id = ?',
      whereArgs: ['local_user'],
    );
  }

  /// Operational wipe: Zeroizes operational events and outbox, strictly preserving personal profile vault!
  Future<void> wipeOperationalData() async {
    final db = await getDatabase();
    await db.transaction((txn) async {
      await txn.delete('outbox');
      await txn.delete('events');
      await txn.delete('gateway_sent');
    });
  }

  /// Emergency wipe (PS-021): operational data AND the peer registry, in one transaction,
  /// followed by VACUUM so deleted pages are not left in the file.
  Future<void> emergencyWipe({bool includeVault = false}) async {
    final db = await getDatabase();
    await db.transaction((txn) async {
      await txn.delete('outbox');
      await txn.delete('events');
      await txn.delete('gateway_sent');
      await txn.delete('peers');
      if (includeVault) await txn.delete('personal_profile');
    });
    try {
      await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
      await db.execute('VACUUM');
    } catch (_) {}
  }

  /// Explicit user-authorized reset: Clears the encrypted personal health vault.
  Future<void> resetFullVault() async {
    final db = await getDatabase();
    await db.delete(
      'personal_profile',
      where: 'profile_id = ?',
      whereArgs: ['local_user'],
    );
  }

  // ---------------------------------------------------------------------------
  // Authorized peer registry (PS-025)
  // ---------------------------------------------------------------------------

  /// Saves or updates a peer in the local SQLite mesh registry.
  Future<void> savePeer(Map<String, dynamic> peerData) async {
    final db = await getDatabase();
    await db.insert(
      'peers',
      peerData,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Lists all peers recorded in the local mesh registry.
  Future<List<Map<String, dynamic>>> getPeers({bool includeRevoked = true}) async {
    final db = await getDatabase();
    return db.query('peers',
        where: includeRevoked ? null : 'revoked = 0', orderBy: 'last_seen_utc DESC');
  }

  /// Looks up a peer by its Node ID or IP address.
  Future<Map<String, dynamic>?> getPeer(String nodeIdOrAddress) async {
    final db = await getDatabase();
    final res = await db.query(
      'peers',
      where: 'node_id = ? OR address = ?',
      whereArgs: [nodeIdOrAddress, nodeIdOrAddress],
      limit: 1,
    );
    return res.isNotEmpty ? res.first : null;
  }

  Future<void> updatePeerFields(String nodeId, Map<String, Object?> fields) async {
    final db = await getDatabase();
    await db.update('peers', fields, where: 'node_id = ?', whereArgs: [nodeId]);
  }

  /// Deletes a peer from the local mesh registry.
  Future<void> deletePeer(String nodeId) async {
    final db = await getDatabase();
    await db.delete('peers', where: 'node_id = ?', whereArgs: [nodeId]);
  }

  /// Closes the database connection.
  Future<void> close() async {
    if (_database != null && _database!.isOpen) {
      await _database!.close();
      _database = null;
    }
  }
}
