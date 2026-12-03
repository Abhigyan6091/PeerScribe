// v1.3.0: "swap what you have" sync, immediate sync triggers, and the internet gateway.
//
// Field scenario: E creates a casualty; D, C, B are PeerScribe phones in between; only A has
// internet. The record must hop E -> D -> C -> B -> A, then go from A to every medical team
// member over the internet, and from there to their nearby phones.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerscribe_mobile/core/clinical/patient_repository.dart';
import 'package:peerscribe_mobile/core/gateway/internet_gateway.dart';
import 'package:peerscribe_mobile/core/gateway/nostr.dart';
import 'package:peerscribe_mobile/core/gateway/network_key.dart';
import 'package:peerscribe_mobile/core/identity/node_identity.dart';
import 'package:peerscribe_mobile/core/protocol/event_factory.dart';
import 'package:peerscribe_mobile/core/settings/app_settings.dart';
import 'package:peerscribe_mobile/core/storage/database_helper.dart';
import 'package:peerscribe_mobile/core/sync/have_summary.dart';
import 'package:peerscribe_mobile/core/sync/lan_sync_service.dart';
import 'package:peerscribe_mobile/core/sync/network_controller.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class Phone {
  final String name;
  final String dir;
  late DatabaseHelper db;
  late NodeIdentity identity;
  late LanSyncService lan;
  late EventFactory factory;
  late PatientRepository repo;
  InternetGateway? gateway;
  int port = 0;
  Phone(this.name, this.dir);

  Future<void> start() async {
    db = DatabaseHelper.atPath('$dir${Platform.pathSeparator}$name.db');
    await db.initDatabase();
    identity = NodeIdentity.isolated();
    await identity.init(store: InMemoryIdentityKeyStore());
    lan = LanSyncService.isolated(db: db, identity: identity);
    port = await lan.startServer(port: 0);
    factory = EventFactory(db: db, identity: identity);
    repo = PatientRepository(db: db);
  }

  Future<void> goOnline(String relayUrl) async {
    gateway = InternetGateway.isolated(db: db, identity: identity, relays: [relayUrl]);
    await gateway!.start();
  }

  Future<void> stop() async {
    await gateway?.stop();
    await lan.stopServer();
    await db.close();
  }

  String get address => '127.0.0.1:$port';
  Future<bool> has(String patientId) async => (await repo.load(patientId)) != null;

  Future<LanSyncResult> syncWith(Phone other) async {
    final r = await lan.syncWithPeer(other.address, expectedPeerNodeId: other.identity.nodeId);
    expect(r.success, isTrue, reason: '$name -> ${other.name}: ${r.errorMessage}');
    return r;
  }
}

/// A tiny NIP-01 relay: stores events (checking id and signature like real relays), answers OK,
/// serves REQ filters (kinds, #t, since) and forwards new events to live subscriptions.
class FakeRelay {
  late HttpServer _server;
  final List<Map<String, dynamic>> stored = [];
  final Map<WebSocket, Map<String, Map<String, dynamic>>> _subs = {};
  int rejected = 0;

  Future<String> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen((req) async {
      final ws = await WebSocketTransformer.upgrade(req);
      _subs[ws] = {};
      ws.listen((data) {
        final m = jsonDecode(data as String) as List;
        if (m[0] == 'EVENT') {
          final ev = (m[1] as Map).cast<String, dynamic>();
          final ok = NostrEvent.fromJson(ev)?.verify() ?? false;
          if (!ok) rejected++;
          ws.add(jsonEncode(['OK', ev['id'], ok, ok ? '' : 'invalid: bad signature']));
          if (!ok) return;
          stored.add(ev);
          _subs.forEach((s, filters) {
            filters.forEach((id, f) {
              if (_matches(f, ev)) s.add(jsonEncode(['EVENT', id, ev]));
            });
          });
        } else if (m[0] == 'REQ') {
          final id = m[1] as String, f = (m[2] as Map).cast<String, dynamic>();
          _subs[ws]![id] = f;
          for (final ev in stored.where((e) => _matches(f, e))) {
            ws.add(jsonEncode(['EVENT', id, ev]));
          }
          ws.add(jsonEncode(['EOSE', id]));
        }
      }, onDone: () => _subs.remove(ws));
    });
    return 'ws://127.0.0.1:${_server.port}';
  }

  /// Stores an event as if another client had published it, and delivers it to live subscribers.
  void inject(Map<String, dynamic> ev) {
    stored.add(ev);
    _subs.forEach((s, filters) {
      filters.forEach((id, f) {
        if (_matches(f, ev)) s.add(jsonEncode(['EVENT', id, ev]));
      });
    });
  }

  bool _matches(Map<String, dynamic> f, Map<String, dynamic> ev) {
    if (f['kinds'] is List && !(f['kinds'] as List).contains(ev['kind'])) return false;
    if (f['since'] is int && (ev['created_at'] as int) < (f['since'] as int)) return false;
    if (f['#t'] is List) {
      final tags = (ev['tags'] as List).where((t) => t[0] == 't').map((t) => t[1]).toSet();
      if (!(f['#t'] as List).any(tags.contains)) return false;
    }
    return true;
  }

  Future<void> close() async {
    for (final s in _subs.keys.toList()) {
      await s.close();
    }
    await _server.close(force: true);
  }
}

Future<void> waitUntil(Future<bool> Function() cond, {Duration timeout = const Duration(seconds: 20)}) async {
  final end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    if (await cond()) return;
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  fail('condition not met within $timeout');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  final phones = <Phone>[];
  Future<Phone> phone(String name) async {
    final p = Phone(name, tmp.path);
    await p.start();
    phones.add(p);
    return p;
  }

  setUp(() async {
    AppSettings().resetForTest();
    tmp = await Directory.systemTemp.createTemp('ps_mesh_');
  });

  tearDown(() async {
    for (final p in phones) {
      await p.stop();
    }
    phones.clear();
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  group('swap-what-you-have sync', () {
    test('E -> D -> C -> B -> A: a casualty hops along the chain even when it is offered back first', () async {
      final e = await phone('E'), d = await phone('D'), c = await phone('C'), b = await phone('B'), a = await phone('A');
      final casualty = await e.repo.createPatient(factory: e.factory);

      await d.syncWith(e); // D gets it from E
      await c.syncWith(d); // C gets it from D
      // C meets D again first. Before 1.3 C sent the record back to D, D acknowledged it as a
      // duplicate, C dropped it from its queue and it never reached B.
      final back = await c.syncWith(d);
      expect(back.eventsSent, 0, reason: 'D already has it: nothing is sent back');
      expect(back.eventsReceived, 0);
      await b.syncWith(c);
      await a.syncWith(b);
      for (final p in [e, d, c, b, a]) {
        expect(await p.has(casualty), isTrue, reason: '${p.name} must have the casualty');
      }
    });

    test('a phone passes a record to ALL its neighbours, not just the first one', () async {
      final hub = await phone('H'), x = await phone('X'), y = await phone('Y'), z = await phone('Z');
      final casualty = await y.repo.createPatient(factory: y.factory);
      await hub.syncWith(y);
      await hub.syncWith(x);
      await z.syncWith(hub); // either side may dial
      expect(await x.has(casualty), isTrue);
      expect(await z.has(casualty), isTrue);
    });

    test('phones that are up to date exchange nothing but the summary', () async {
      final a = await phone('A'), b = await phone('B');
      await a.repo.createPatient(factory: a.factory);
      await b.repo.createPatient(factory: b.factory);
      final first = await a.syncWith(b);
      expect(first.eventsSent, 1);
      expect(first.eventsReceived, 1);
      final again = await a.syncWith(b);
      expect(again.eventsSent, 0);
      expect(again.eventsReceived, 0);
      expect(await a.db.getOutboxCount(), 0, reason: 'everything B holds counts as delivered');
    });

    test('text records are sent before photos', () async {
      final a = await phone('A');
      final p = await a.repo.createPatient(factory: a.factory);
      await a.factory.record(entityId: p, eventType: 'PHOTO_ATTACHED', payload: {'image_base64': 'x' * 5000, 'mime_type': 'image/jpeg'});
      await a.factory.record(entityId: p, eventType: 'OBSERVATION_RECORDED', payload: {'text': 'conscious, bleeding left arm'});
      final (page, _) = await a.db.getEventsPeerLacks((_, __) => false, limit: 10);
      expect(page.last.eventType, 'PHOTO_ATTACHED');
      expect(page.indexWhere((e) => e.eventType == 'OBSERVATION_RECORDED'), lessThan(page.length - 1));
    });

    test('summary never claims a record that is missing (gaps are listed)', () {
      final h = HaveSummary.fromSequences({'n1': [1, 2, 3, 5, 9], 'n2': [2]});
      expect(h.has('n1', 3), isTrue);
      expect(h.has('n1', 4), isFalse);
      expect(h.has('n1', 6), isFalse);
      expect(h.has('n1', 9), isTrue);
      expect(h.has('n1', 10), isFalse);
      expect(h.has('n2', 1), isFalse);
      expect(h.has('n3', 1), isFalse);
      final round = HaveSummary.fromJson(jsonDecode(jsonEncode(h.toJson())))!;
      for (var s = 0; s < 12; s++) {
        expect(round.has('n1', s), h.has('n1', s));
      }
      expect(HaveSummary.fromJson({'bad': 'x', 'n1': {'m': -1}})!.actors, isEmpty);
    });

  });

  group('sync triggers', () {
    test('auto sync runs every 15 s nearby; internet full sync every 2 min; down relays retried every 30 s', () {
      expect(NetworkController.tickInterval, const Duration(seconds: 15));
      expect(InternetGateway.fullSyncInterval, const Duration(minutes: 2));
      expect(InternetGateway.reconnectInterval, const Duration(seconds: 30));
    });

    test('a new casualty is sent to a nearby phone at once, without waiting for the timer', () async {
      final ips = await LanSyncService().getLocalIpAddresses();
      if (ips.isEmpty) {
        markTestSkipped('No Wi-Fi/Ethernet IPv4 interface on this host');
        return;
      }
      final dbPath = '${tmp.path}${Platform.pathSeparator}main.db';
      final main = DatabaseHelper();
      await main.close();
      main.setDatabasePath(dbPath);
      await main.initDatabase();
      await NodeIdentity().init(store: InMemoryIdentityKeyStore());
      LanSyncService().clearNodeIdOverride();
      final nc = NetworkController();
      nc.tieBreakWait = Duration.zero;
      await nc.start();
      final b = await phone('B');
      try {
        // B comes into range: synced at once (new device connected).
        final first = nc.syncResults.firstWhere((r) => r.peerNodeId == b.identity.nodeId && r.success);
        nc.onPeerSeen(b.identity.nodeId, [ips.first], b.port, null, 'LAN');
        await first.timeout(const Duration(seconds: 10));

        // New casualty on this phone: B has it within a few seconds, long before the 15 s tick.
        final sw = Stopwatch()..start();
        final p = await PatientRepository().createPatient();
        await waitUntil(() => b.has(p), timeout: const Duration(seconds: 10));
        expect(sw.elapsed, lessThan(NetworkController.tickInterval));
      } finally {
        await nc.stop();
        nc.tieBreakWait = const Duration(seconds: 8);
        await main.close();
      }
    });
  });

  group('internet gateway', () {
    late FakeRelay relay;
    late String url;
    setUp(() async {
      relay = FakeRelay();
      url = await relay.start();
    });
    tearDown(() async => relay.close());

    test('A (online) uploads; a responder far away who never met anyone gets it and passes it on', () async {
      final e = await phone('E'), a = await phone('A'), far = await phone('Far'), farNeighbour = await phone('FarN');
      // No team codes: Far has never met A, E or anyone else.
      final casualty = await e.repo.createPatient(factory: e.factory);
      await a.syncWith(e); // the record reached A through the mesh

      await a.goOnline(url);
      await far.goOnline(url);
      await waitUntil(() => far.has(casualty));
      expect(relay.rejected, 0, reason: 'every upload is a valid signed Nostr event');
      expect(relay.stored.every((ev) => !(ev['content'] as String).contains('PATIENT_CREATED')),
          isTrue, reason: 'relays only see ciphertext');

      await farNeighbour.syncWith(far); // and on to phones near Far, without internet
      expect(await farNeighbour.has(casualty), isTrue);
    });

    test('a new record goes online at once, without waiting for the 2-minute sync', () async {
      final a = await phone('A'), b = await phone('B');
      await a.goOnline(url);
      await b.goOnline(url);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final sw = Stopwatch()..start();
      final casualty = await a.repo.createPatient(factory: a.factory);
      await waitUntil(() => b.has(casualty), timeout: const Duration(seconds: 10));
      expect(sw.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('"sync now" uploads what is pending and fetches what was missed', () async {
      final a = await phone('A'), b = await phone('B');
      await a.goOnline(url);
      await b.goOnline(url);
      await b.gateway!.stop(); // B misses A's upload
      final casualty = await a.repo.createPatient(factory: a.factory);
      await waitUntil(() async => (await a.db.getGatewayPendingCount()) == 0);
      await b.goOnline(url);
      await b.gateway!.syncNow();
      await waitUntil(() => b.has(casualty));
    });

    test('uploads that are not PeerScribe records are ignored', () async {
      final b = await phone('B');
      await b.goOnline(url);
      final k = NostrKey.generate();
      relay.inject(NostrEvent.sign(k, kind: peerscribeNostrKind, tags: [
        ['d', 'x'],
        ['t', NetworkKey.instance.tag],
      ], content: jsonEncode({'v': 1, 'k': 'someone-else', 'n': 'AAAA', 'c': 'AAAA'})).toJson());
      relay.inject(NostrEvent.sign(k, kind: peerscribeNostrKind, tags: [
        ['d', 'y'],
        ['t', NetworkKey.instance.tag],
      ], content: jsonEncode({'v': 1, 'k': NetworkKey.instance.id, 'n': base64.encode(List.filled(12, 1)), 'c': base64.encode(List.filled(40, 2))})).toJson());
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(b.gateway!.status.downloaded, 0);
      expect(await b.db.getEventCount(), 0);
    });

    test('photos are uploaded after text, in parts, and arrive intact', () async {
      final a = await phone('A'), b = await phone('B');
      final p = await a.repo.createPatient(factory: a.factory);
      final rnd = Random(7);
      final photo = base64.encode(List<int>.generate(120000, (_) => rnd.nextInt(256)));
      final photoEv = await a.factory.record(entityId: p, eventType: 'PHOTO_ATTACHED', payload: {'image_base64': photo, 'mime_type': 'image/jpeg'});
      final note = await a.factory.record(entityId: p, eventType: 'OBSERVATION_RECORDED', payload: {'text': 'airway clear'});

      await a.goOnline(url);
      await b.goOnline(url);
      await waitUntil(() async => (await b.db.getEventById(photoEv.eventId)) != null, timeout: const Duration(seconds: 30));
      expect((await b.db.getEventById(photoEv.eventId))!.payload['image_base64'], photo);
      expect(await b.db.getEventById(note.eventId), isNotNull);
      final firstChunk = relay.stored.indexWhere((ev) => (ev['content'] as String).contains('"g":'));
      expect(firstChunk, greaterThan(0), reason: 'the text batch is stored before any photo part');
      expect(relay.stored.where((ev) => (ev['content'] as String).contains('"g":')).length, greaterThan(1));
    });

    test('a phone with no internet keeps records queued and uploads them when it comes online', () async {
      final a = await phone('A');
      final casualty = await a.repo.createPatient(factory: a.factory);
      a.gateway = InternetGateway.isolated(db: a.db, identity: a.identity, relays: ['ws://127.0.0.1:1']);
      await a.gateway!.start();
      await Future<void>.delayed(const Duration(seconds: 1));
      expect(a.gateway!.status.online, isFalse);
      expect(await a.db.getGatewayPendingCount(), greaterThan(0));
      await a.gateway!.stop();

      final b = await phone('B');
      await a.goOnline(url);
      await b.goOnline(url);
      await waitUntil(() async => (await a.db.getGatewayPendingCount()) == 0);
      expect(await b.has(casualty), isTrue);
    });
  });
}
