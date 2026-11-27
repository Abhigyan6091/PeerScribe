// Database regressions: schema v1 -> v2 migration on an existing v1.1.3 database, FK and WAL
// pragmas, atomic idempotent inserts under concurrency, outbox paging, corrupted-row
// tolerance, persistence across restart and emergency wipe (PS-018, PS-021, PS-025, PS-036).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerscribe_mobile/core/identity/node_identity.dart';
import 'package:peerscribe_mobile/core/protocol/event_factory.dart';
import 'package:peerscribe_mobile/core/protocol/event_model.dart';
import 'package:peerscribe_mobile/core/settings/app_settings.dart';
import 'package:peerscribe_mobile/core/storage/database_helper.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

PeerScribeEvent e(String id, {String entity = 'pt_1', int seq = 1}) => PeerScribeEvent(
      eventId: id,
      operationId: 'OP_T',
      entityId: entity,
      eventType: 'OBSERVATION_RECORDED',
      actorId: 'node_x',
      actorSequence: seq,
      lamportTimestamp: seq,
      occurredAtUtc: DateTime.now().toUtc().toIso8601String(),
      payload: {'text': 'x' * 100},
    );

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late String path;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ps_db_reg_');
    path = '${tmp.path}${Platform.pathSeparator}t.db';
    AppSettings().resetForTest();
  });

  tearDown(() {
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('migrates an existing v1 (1.1.3) database to v2 without losing data', () async {
    // Build a v1 database exactly as 1.1.3 created it.
    final v1 = await databaseFactory.openDatabase(path,
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: (db, _) async {
            await db.execute('CREATE TABLE events (event_id TEXT PRIMARY KEY NOT NULL, operation_id TEXT NOT NULL, entity_id TEXT NOT NULL, event_type TEXT NOT NULL, actor_id TEXT NOT NULL, actor_sequence INTEGER NOT NULL, lamport_timestamp INTEGER NOT NULL, occurred_at_utc TEXT NOT NULL, payload_json TEXT NOT NULL, raw_json TEXT NOT NULL)');
            await db.execute("CREATE TABLE outbox (event_id TEXT PRIMARY KEY NOT NULL, enqueued_at_utc TEXT NOT NULL, retry_count INTEGER DEFAULT 0, last_attempt_utc TEXT, status TEXT DEFAULT 'QUEUED', FOREIGN KEY(event_id) REFERENCES events(event_id) ON DELETE CASCADE)");
            await db.execute('CREATE TABLE operations (operation_id TEXT PRIMARY KEY NOT NULL, name TEXT NOT NULL, started_at_utc TEXT NOT NULL, status TEXT NOT NULL, metadata_json TEXT)');
            await db.execute('CREATE TABLE personal_profile (profile_id TEXT PRIMARY KEY NOT NULL, encrypted_payload TEXT NOT NULL, iv_base64 TEXT NOT NULL, auth_tag_base64 TEXT, is_synthetic_demo INTEGER DEFAULT 0, updated_at_utc TEXT NOT NULL)');
            await db.execute('CREATE TABLE peers (node_id TEXT PRIMARY KEY NOT NULL, device_name TEXT, address TEXT NOT NULL, port INTEGER NOT NULL, medium TEXT NOT NULL, pairing_status TEXT NOT NULL, session_id TEXT, session_token TEXT, session_key_base64 TEXT, last_seen_utc TEXT NOT NULL)');
          },
        ));
    final legacy = PeerScribeEvent(
      eventId: 'evt_legacy_1',
      operationId: 'OP_MOBILE_TACTICAL_01',
      entityId: 'pt_legacy',
      eventType: 'OBSERVATION_RECORDED',
      actorId: 'node_mobile_flutter',
      actorSequence: 1,
      lamportTimestamp: 1,
      occurredAtUtc: '2026-11-01T10:00:00.000Z',
      payload: {'observation': 'legacy note'},
    );
    await v1.insert('events', {
      'event_id': legacy.eventId,
      'operation_id': legacy.operationId,
      'entity_id': legacy.entityId,
      'event_type': legacy.eventType,
      'actor_id': legacy.actorId,
      'actor_sequence': 1,
      'lamport_timestamp': 1,
      'occurred_at_utc': legacy.occurredAtUtc,
      'payload_json': '{}',
      'raw_json': legacy.toJson(),
    });
    await v1.insert('outbox', {'event_id': legacy.eventId, 'enqueued_at_utc': legacy.occurredAtUtc});
    await v1.insert('peers', {
      'node_id': 'node_old', 'address': '10.0.0.2', 'port': 4322, 'medium': 'LAN', 'pairing_status': 'PAIRED',
      'session_key_base64': 'c2VjcmV0', 'last_seen_utc': '2026-11-01T10:00:00Z'
    });
    await v1.close();

    final db = DatabaseHelper.atPath(path);
    await db.initDatabase();
    expect(await db.getSchemaVersion(), databaseSchemaVersion);
    expect((await db.getEventById('evt_legacy_1'))!.payload['observation'], 'legacy note');
    expect(await db.getOutboxCount(), 1);
    final peer = (await db.getPeer('node_old'))!;
    expect(peer['revoked'], 0);
    expect(peer['session_key_base64'], isNull, reason: 'v2 never keeps session secrets at rest');
    expect(peer.containsKey('identity_public_key'), isTrue);
    await db.close();
  });

  test('foreign keys are enforced and WAL journaling is active (PS-036)', () async {
    final db = DatabaseHelper.atPath(path);
    await db.initDatabase();
    final raw = await db.getDatabase();
    expect((await raw.rawQuery('PRAGMA foreign_keys')).first.values.first, 1);
    expect(await db.getJournalMode(), 'wal');
    await expectLater(raw.insert('outbox', {'event_id': 'missing', 'enqueued_at_utc': 'x'}), throwsA(anything));
    await db.insertEvent(e('evt_fk_1'));
    await raw.delete('events', where: 'event_id = ?', whereArgs: ['evt_fk_1']);
    expect(await db.getOutboxCount(), 0, reason: 'ON DELETE CASCADE now applies');
    await db.close();
  });

  test('concurrent duplicate inserts store exactly one copy and never throw', () async {
    final db = DatabaseHelper.atPath(path);
    await db.initDatabase();
    final results = await Future.wait(List.generate(20, (_) => db.insertEvent(e('evt_dup_1'))));
    expect(results.where((r) => r), hasLength(1));
    expect(await db.getEventCount(), 1);
    expect(await db.getOutboxCount(), 1);
    await db.close();
  });

  test('outbox pages respect count and byte limits and exclusions', () async {
    final db = DatabaseHelper.atPath(path);
    await db.initDatabase();
    for (var i = 1; i <= 30; i++) {
      await db.insertEvent(e('evt_page_$i', seq: i));
    }
    expect(await db.getOutboxPage(limit: 10), hasLength(10));
    final small = await db.getOutboxPage(limit: 100, maxBytes: 1500);
    expect(small.length, inInclusiveRange(1, 5));
    final excl = await db.getOutboxPage(limit: 100, excludeEventIds: {'evt_page_1', 'evt_page_2'});
    expect(excl.map((x) => x.eventId), isNot(contains('evt_page_1')));
    expect(await db.getOutboxPage(limit: 100, excludeActorId: 'node_x'), isEmpty);
    await db.close();
  });

  test('a corrupted row does not make the patient unreadable', () async {
    final db = DatabaseHelper.atPath(path);
    await db.initDatabase();
    await db.insertEvent(e('evt_ok_1'));
    final raw = await db.getDatabase();
    await raw.insert('events', {
      'event_id': 'evt_corrupt', 'operation_id': 'OP_T', 'entity_id': 'pt_1', 'event_type': 'X', 'actor_id': 'a',
      'actor_sequence': 2, 'lamport_timestamp': 2, 'occurred_at_utc': 'x', 'payload_json': '{', 'raw_json': '{not json'
    });
    expect((await db.getEventsForPatient('pt_1')).map((x) => x.eventId), ['evt_ok_1']);
    await db.close();
  });

  test('events written via the factory persist across close/reopen with correct sequence and causality', () async {
    var db = DatabaseHelper.atPath(path);
    await db.initDatabase();
    final store = InMemoryIdentityKeyStore();
    final id = NodeIdentity.isolated();
    await id.init(store: store);
    final f = EventFactory(db: db, identity: id);
    final e1 = await f.record(entityId: 'pt_9', eventType: 'PATIENT_CREATED', payload: {'ephemeral_id': 'TAG-AAAA-AAAA'});
    final e2 = await f.record(entityId: 'pt_9', eventType: 'TRIAGE_STATUS_CHANGED', payload: {'triage_category': 'RED'});
    expect(e1.actorId, id.nodeId);
    expect(e2.actorSequence, e1.actorSequence + 1);
    expect(e2.lamportTimestamp, greaterThan(e1.lamportTimestamp));
    expect(e2.causalContext[id.nodeId], e1.actorSequence);
    expect(e2.signature, isNotNull);
    expect(e2.actorRole, 'MEDICAL_RESPONDER');
    await db.close();

    db = DatabaseHelper.atPath(path);
    await db.initDatabase();
    final id2 = NodeIdentity.isolated();
    await id2.init(store: store);
    expect(id2.nodeId, id.nodeId);
    final stored = await db.getEventsForPatient('pt_9');
    expect(stored.map((x) => x.eventId), [e1.eventId, e2.eventId]);
    expect(stored.last.signature!.sig, e2.signature!.sig);
    await db.close();
  });

  test('role restrictions are enforced before anything is written', () async {
    final db = DatabaseHelper.atPath(path);
    await db.initDatabase();
    final id = NodeIdentity.isolated();
    await id.init(store: InMemoryIdentityKeyStore());
    final f = EventFactory(db: db, identity: id);
    expect(
      () => f.record(entityId: 'pt_1', eventType: 'TRIAGE_STATUS_CHANGED', payload: {'triage_category': 'RED'}, role: ResponderRole.participant),
      throwsA(isA<EventAuthorizationException>()),
    );
    expect(await db.getEventCount(), 0);
    await db.close();
  });

  test('emergency wipe removes events, outbox and peers but can keep the vault', () async {
    final db = DatabaseHelper.atPath(path);
    await db.initDatabase();
    await db.insertEvent(e('evt_w1'));
    await db.savePeer({'node_id': 'n', 'address': 'a', 'port': 1, 'medium': 'LAN', 'pairing_status': 'PAIRED', 'last_seen_utc': 'x'});
    await db.saveEncryptedProfile(encryptedPayload: 'c', ivBase64: 'i');
    await db.emergencyWipe();
    expect(await db.getEventCount(), 0);
    expect(await db.getOutboxCount(), 0);
    expect(await db.getPeers(), isEmpty);
    expect(await db.getEncryptedProfile(), isNotNull);
    await db.emergencyWipe(includeVault: true);
    expect(await db.getEncryptedProfile(), isNull);
    await db.close();
  });
}
