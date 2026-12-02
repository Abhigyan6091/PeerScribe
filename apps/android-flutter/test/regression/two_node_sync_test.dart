// Two real PeerScribe nodes in one process (own SQLite file, own Ed25519 identity, own HTTP
// server on loopback). Regression coverage for PS-002, PS-006, PS-011, PS-012, PS-018, PS-025
// and the offline-first scenarios A–G of the v1.2 brief.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerscribe_mobile/core/clinical/patient_projection.dart';
import 'package:peerscribe_mobile/core/clinical/patient_repository.dart';
import 'package:peerscribe_mobile/core/identity/node_identity.dart';
import 'package:peerscribe_mobile/core/protocol/event_factory.dart';
import 'package:peerscribe_mobile/core/protocol/event_model.dart';
import 'package:peerscribe_mobile/core/protocol/event_signing.dart';
import 'package:peerscribe_mobile/core/settings/app_settings.dart';
import 'package:peerscribe_mobile/core/storage/database_helper.dart';
import 'package:peerscribe_mobile/core/sync/lan_sync_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class TestNode {
  final String name;
  final String dbPath;
  final InMemoryIdentityKeyStore keyStore;
  late DatabaseHelper db;
  late NodeIdentity identity;
  late LanSyncService lan;
  late EventFactory factory;
  late PatientRepository repo;
  int port = 0;

  TestNode(this.name, this.dbPath, this.keyStore);

  /// (Re)starts the node from its persisted database and identity — also used to simulate an
  /// app restart: all in-memory sessions are gone afterwards.
  Future<void> start() async {
    db = DatabaseHelper.atPath(dbPath);
    await db.initDatabase();
    identity = NodeIdentity.isolated();
    await identity.init(store: keyStore);
    lan = LanSyncService.isolated(db: db, identity: identity);
    port = await lan.startServer(port: 0);
    factory = EventFactory(db: db, identity: identity);
    repo = PatientRepository(db: db);
  }

  Future<void> stop() async {
    await lan.stopServer();
    await db.close();
  }

  String get address => '127.0.0.1:$port';
  Future<List<PeerScribeEvent>> events() => db.getAllEvents();
  Future<ProjectedPatient?> patient(String id) => repo.load(id);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null; // real sockets; flutter_test's fake client answers 400
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  late TestNode a;
  late TestNode b;

  setUp(() async {
    AppSettings().resetForTest();
    tmp = await Directory.systemTemp.createTemp('ps_two_node_');
    a = TestNode('A', '${tmp.path}${Platform.pathSeparator}a.db', InMemoryIdentityKeyStore());
    b = TestNode('B', '${tmp.path}${Platform.pathSeparator}b.db', InMemoryIdentityKeyStore());
    await a.start();
    await b.start();
  });

  tearDown(() async {
    await a.stop();
    await b.stop();
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<LanSyncResult> pairAndSync(TestNode from, TestNode to) =>
      from.lan.syncWithPeer(to.address, pairingPin: to.lan.generatePairingCode());

  test('each installation has a unique identity derived from its own key (PS-006)', () async {
    expect(a.identity.nodeId, isNot(b.identity.nodeId));
    expect(a.lan.nodeId, a.identity.nodeId);
    expect(a.identity.nodeId, NodeIdentity.nodeIdForPublicKey(a.identity.publicKey));
    // Restart keeps the same identity.
    final before = a.identity.nodeId;
    await a.stop();
    await a.start();
    expect(a.identity.nodeId, before);
  });

  test('A/B/C/D/E: offline patients on both phones sync both ways without duplicates', () async {
    final pa = await a.repo.createPatient(factory: a.factory); // A, offline
    final pb = await b.repo.createPatient(factory: b.factory); // B, offline

    final r1 = await pairAndSync(a, b);
    expect(r1.success, isTrue, reason: r1.errorMessage);
    expect(r1.eventsSent, 1);
    expect(r1.eventsReceived, 1);
    expect(await a.patient(pb), isNotNull);
    expect(await b.patient(pa), isNotNull);

    final countA = (await a.events()).length;
    final countB = (await b.events()).length;
    final r2 = await a.lan.syncWithPeer(b.address, expectedPeerNodeId: b.identity.nodeId);
    expect(r2.success, isTrue, reason: r2.errorMessage);
    expect(r2.eventsReceived, 0);
    expect((await a.events()).length, countA);
    expect((await b.events()).length, countB);

    // Tags are distinct even though both phones created their first casualty.
    expect((await a.patient(pa))!.ephemeralId, isNot((await a.patient(pb))!.ephemeralId));
  });

  test('F: concurrent disagreeing triage is retained and flagged on both phones; later re-triage supersedes', () async {
    final p = await a.repo.createPatient(factory: a.factory);
    expect((await pairAndSync(a, b)).success, isTrue);

    await a.factory.record(entityId: p, eventType: 'TRIAGE_STATUS_CHANGED', payload: {'triage_category': 'GREEN'});
    await b.factory.record(entityId: p, eventType: 'TRIAGE_STATUS_CHANGED', payload: {'triage_category': 'RED'});

    final r = await a.lan.syncWithPeer(b.address, expectedPeerNodeId: b.identity.nodeId);
    expect(r.success, isTrue, reason: r.errorMessage);
    expect(r.divergencesFlagged, greaterThanOrEqualTo(1));

    for (final n in [a, b]) {
      final proj = (await n.patient(p))!;
      expect(proj.activeTriage, 'CONFLICT', reason: 'node ${n.name}');
      expect(proj.divergentCategories, containsAll(['GREEN', 'RED']));
      expect(proj.triageHistory.length, 2);
      expect(proj.divergenceFlags.where((f) => f['resolved'] != true), hasLength(1));
    }

    // A responder on A, having seen both, re-assesses: causally later -> supersedes both.
    await a.factory.record(entityId: p, eventType: 'TRIAGE_STATUS_CHANGED', payload: {'triage_category': 'YELLOW'});
    await a.lan.syncWithPeer(b.address, expectedPeerNodeId: b.identity.nodeId);
    expect((await b.patient(p))!.activeTriage, 'YELLOW');
  });

  test('G: after both apps restart, paired devices reconnect without a code and data persists', () async {
    final p = await a.repo.createPatient(factory: a.factory);
    expect((await pairAndSync(a, b)).success, isTrue);

    await a.stop();
    await b.stop();
    await a.start();
    await b.start();

    expect(await b.patient(p), isNotNull, reason: 'B persisted the synced patient');
    await a.factory.record(entityId: p, eventType: 'VITALS_RECORDED', payload: {'heart_rate': 110});
    final r = await a.lan.syncWithPeer(b.address, expectedPeerNodeId: b.identity.nodeId);
    expect(r.success, isTrue, reason: r.errorMessage);
    expect((await b.patient(p))!.vitals.single['heart_rate'], 110);
  });

  test('no code needed: two phones connect and sync automatically on first contact', () async {
    final pa = await a.repo.createPatient(factory: a.factory);
    final pb = await b.repo.createPatient(factory: b.factory);
    final r = await a.lan.syncWithPeer(b.address); // no pairing code at all
    expect(r.success, isTrue, reason: r.errorMessage);
    expect(await b.patient(pa), isNotNull);
    expect(await a.patient(pb), isNotNull);
    // Both sides pinned each other's identity key (trust on first use).
    expect((await a.db.getPeer(b.identity.nodeId))!['identity_public_key'], b.identity.publicKeyBase64);
    expect((await b.db.getPeer(a.identity.nodeId))!['identity_public_key'], a.identity.publicKeyBase64);
  });

  test('unknown devices are refused when auto-connect is off, unless allowed (PS-002)', () async {
    await a.repo.createPatient(factory: a.factory);
    b.lan.autoAccept = () => false;

    final r1 = await a.lan.syncWithPeer(b.address);
    expect(r1.success, isFalse);
    expect(r1.errorMessage, contains('Auto-connect is off'));
    expect(await b.db.getEventCount(), 0, reason: 'nothing from A reached B');

    // Direct bundle POST without a session -> 401.
    final client = HttpClient();
    final req = await client.postUrl(Uri.parse('http://${b.address}/api/v1/sync/bundle'));
    req.headers.contentType = ContentType.json;
    req.write(json.encode({'encrypted_payload': {}}));
    final res = await req.close();
    expect(res.statusCode, HttpStatus.unauthorized);
    client.close();

    // B's user explicitly allows A -> A can connect.
    await b.lan.allowPeer(a.identity.nodeId);
    final r2 = await a.lan.syncWithPeer(b.address);
    expect(r2.success, isTrue, reason: r2.errorMessage);
  });

  test('a client with auto-connect off does not connect to unknown devices either', () async {
    a.lan.autoAccept = () => false;
    final r = await a.lan.syncWithPeer(b.address);
    expect(r.success, isFalse);
    expect(await a.db.getPeer(b.identity.nodeId), anyOf(isNull, predicate((Map p) => p['pairing_status'] != 'PAIRED')));
  });

  test('legacy (desktop) pairing code: wrong code x3 then lockout', () async {
    b.lan.generatePairingCode();
    final codes = <int>[];
    for (var i = 0; i < 4; i++) {
      try {
        await a.lan.pairWithPeer(b.address, 'WRNG-CODE');
      } on HttpException catch (e) {
        codes.add(int.parse(RegExp(r'HTTP (\d+)').firstMatch(e.message)!.group(1)!));
      }
      b.lan.generatePairingCode();
    }
    expect(codes.take(3), everyElement(HttpStatus.unauthorized));
    expect(codes.last, HttpStatus.tooManyRequests);
  });

  test('pairing codes are on-demand, single-use, expire, and a second device can pair later (PS-012)', () async {
    expect(b.lan.pairingPin, isEmpty, reason: 'no code exists until the user generates one');
    final code = b.lan.generatePairingCode(ttlSeconds: 1);
    expect(code, matches(RegExp(r'^[A-Z2-9]{4}-[A-Z2-9]{4}$')));
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    expect(() => a.lan.pairWithPeer(b.address, code), throwsA(isA<HttpException>()));

    final fresh = b.lan.generatePairingCode();
    await a.lan.pairWithPeer(b.address, fresh);
    expect(b.lan.pairingPin, isEmpty, reason: 'single use');

    // A third device pairs with B using a newly generated code.
    final c = TestNode('C', '${tmp.path}${Platform.pathSeparator}c.db', InMemoryIdentityKeyStore());
    await c.start();
    try {
      final r = await pairAndSync(c, b);
      expect(r.success, isTrue, reason: r.errorMessage);
      expect((await b.lan.getAuthorizedPeers()).map((p) => p['node_id']), containsAll([a.identity.nodeId, c.identity.nodeId]));
    } finally {
      await c.stop();
    }
  });

  test('both sides see the same SAS verification code', () async {
    final host = b.lan.incomingPairings.first;
    final creds = await a.lan.pairWithPeer(b.address, b.lan.generatePairingCode());
    final event = await host;
    expect(event['sas'], creds['sas']);
    expect(event['peerNodeId'], a.identity.nodeId);
    expect(creds['identityPinned'], isTrue);
  });

  test('blocking a device stops all sync, including live sessions; unblocking restores it (PS-025)', () async {
    final p = await a.repo.createPatient(factory: a.factory);
    expect((await a.lan.syncWithPeer(b.address)).success, isTrue);

    await b.lan.blockPeer(a.identity.nodeId);
    await a.factory.record(entityId: p, eventType: 'VITALS_RECORDED', payload: {'heart_rate': 99});
    final r1 = await a.lan.syncWithPeer(b.address, expectedPeerNodeId: b.identity.nodeId);
    expect(r1.success, isFalse, reason: 'live session must be rejected after blocking');
    expect((await b.patient(p))!.vitals, isEmpty);

    // A fresh connection attempt is refused too, even with auto-connect on.
    a.lan.clearClientSessions();
    final r2 = await a.lan.syncWithPeer(b.address, expectedPeerNodeId: b.identity.nodeId);
    expect(r2.success, isFalse);
    expect(r2.errorMessage, contains('blocked'));
    expect((await b.patient(p))!.vitals, isEmpty);

    await b.lan.unblockPeer(a.identity.nodeId);
    final r3 = await a.lan.syncWithPeer(b.address, expectedPeerNodeId: b.identity.nodeId);
    expect(r3.success, isTrue, reason: r3.errorMessage);
    expect((await b.patient(p))!.vitals.single['heart_rate'], 99);
  });

  test('a device blocked locally is never contacted', () async {
    await a.lan.blockPeer(b.identity.nodeId);
    final r = await a.lan.syncWithPeer(b.address, expectedPeerNodeId: b.identity.nodeId);
    expect(r.success, isFalse);
    expect(await b.db.getPeer(a.identity.nodeId), isNull, reason: 'B never heard from A');
  });

  test('forged, tampered and unsigned relayed events are rejected and never acknowledged (PS-011)', () async {
    final p = await a.repo.createPatient(factory: a.factory);
    expect((await pairAndSync(a, b)).success, isTrue);

    // 1a. Unsigned event claiming a third author, relayed by A -> server must reject it.
    await a.db.insertEvent(PeerScribeEvent(
      eventId: 'evt_forged_third_001',
      operationId: 'OP_MOBILE_TACTICAL_01',
      entityId: p,
      eventType: 'DIVERGENCE_RESOLVED',
      actorId: 'node_000000000000000000000000',
      actorSequence: 1,
      lamportTimestamp: 98,
      occurredAtUtc: DateTime.now().toUtc().toIso8601String(),
      payload: {'resolved_category': 'BLACK'},
    ));
    // 1b. Unsigned event claiming to be authored by B itself (never accepted by B).
    await a.db.insertEvent(PeerScribeEvent(
      eventId: 'evt_forged_as_b_0001',
      operationId: 'OP_MOBILE_TACTICAL_01',
      entityId: p,
      eventType: 'DIVERGENCE_RESOLVED',
      actorId: b.identity.nodeId,
      actorSequence: 99,
      lamportTimestamp: 99,
      occurredAtUtc: DateTime.now().toUtc().toIso8601String(),
      payload: {'resolved_category': 'BLACK'},
    ));
    // 2. Correctly signed by A, then payload tampered.
    final signed = await a.factory.build(entityId: p, eventType: 'TRIAGE_STATUS_CHANGED', payload: {'triage_category': 'GREEN'});
    final tampered = PeerScribeEvent.fromMap({...signed.toMap(), 'payload': {'triage_category': 'BLACK'}});
    await a.db.insertEvent(tampered);
    // 3. Signed but role lacks capability (participant triage).
    final participant = await EventSigner.sign(
        PeerScribeEvent.fromMap({...signed.toUnsignedMap(), 'event_id': 'evt_participant_triage_1', 'actor_role': 'PARTICIPANT'}),
        identity: a.identity);
    await a.db.insertEvent(participant);

    final r = await a.lan.syncWithPeer(b.address, expectedPeerNodeId: b.identity.nodeId);
    expect(r.success, isTrue, reason: r.errorMessage);
    expect(r.eventsRejected, 3);
    expect(await b.db.getEventById('evt_forged_third_001'), isNull);
    expect(await b.db.getEventById('evt_forged_as_b_0001'), isNull);
    expect(await b.db.getEventById(signed.eventId), isNull);
    expect(await b.db.getEventById('evt_participant_triage_1'), isNull);
    expect((await b.patient(p))!.activeTriage, 'UNASSESSED');
    // Not acknowledged -> still queued on A for investigation, not silently dropped.
    expect((await a.db.getOutbox()).map((e) => e.eventId), containsAll(['evt_forged_third_001', signed.eventId]));
  });

  test('large outboxes sync in bounded pages (PS-018)', () async {
    final p = await a.repo.createPatient(factory: a.factory);
    for (var i = 0; i < 649; i++) {
      await a.factory.record(entityId: p, eventType: 'VITALS_RECORDED', payload: {'heart_rate': 60 + i % 100});
    }
    final r = await pairAndSync(a, b);
    expect(r.success, isTrue, reason: r.errorMessage);
    expect(r.eventsSent, 650);
    expect(await b.db.getEventCount(), 650);
    expect(await a.db.getOutboxCount(), 0);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('interrupted sync keeps events queued and they are delivered on the next attempt', () async {
    final p = await a.repo.createPatient(factory: a.factory);
    expect((await pairAndSync(a, b)).success, isTrue);
    await a.factory.record(entityId: p, eventType: 'VITALS_RECORDED', payload: {'heart_rate': 120});

    await b.lan.stopServer(); // peer goes out of range
    final failed = await a.lan.syncWithPeer(b.address, expectedPeerNodeId: b.identity.nodeId);
    expect(failed.success, isFalse);
    expect(await a.db.getOutboxCount(), 1);

    await b.lan.startServer(port: b.port); // back in range
    final ok = await a.lan.syncWithPeer(b.address, expectedPeerNodeId: b.identity.nodeId);
    expect(ok.success, isTrue, reason: ok.errorMessage);
    expect((await b.patient(p))!.vitals.single['heart_rate'], 120);
    expect(await a.db.getOutboxCount(), 0);
  });
}
