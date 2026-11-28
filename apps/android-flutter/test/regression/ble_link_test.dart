// Bluetooth data link: framing + end-to-end sync between two real PeerScribe nodes over a
// simulated GATT radio (no HTTP servers, no shared IP network). The simulated radio passes
// frames exactly like BleLinkBridge.kt does (client writes -> server, notifications -> client);
// real radio behaviour must still be verified on two phones.
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerscribe_mobile/core/clinical/patient_repository.dart';
import 'package:peerscribe_mobile/core/identity/node_identity.dart';
import 'package:peerscribe_mobile/core/protocol/event_factory.dart';
import 'package:peerscribe_mobile/core/settings/app_settings.dart';
import 'package:peerscribe_mobile/core/storage/database_helper.dart';
import 'package:peerscribe_mobile/core/sync/ble_framing.dart';
import 'package:peerscribe_mobile/core/sync/ble_link.dart';
import 'package:peerscribe_mobile/core/sync/lan_sync_service.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// In-memory "air" between simulated GATT endpoints, addressed by fake MAC.
class FakeRadio {
  final Map<String, FakeBlePlatform> endpoints = {};
  final int att;
  bool linkUp = true;
  int framesOnAir = 0;
  int? dropAfterFrames; // simulate the link breaking mid-transfer
  FakeRadio({this.att = 182});

  void _transmit(void Function() deliver) {
    if (!linkUp) throw StateError('link down');
    framesOnAir++;
    if (dropAfterFrames != null && framesOnAir >= dropAfterFrames!) {
      linkUp = false;
      for (final e in endpoints.values) {
        for (final a in endpoints.keys) {
          e._onClientDisconnected?.call(a);
        }
      }
      throw StateError('link dropped');
    }
    scheduleMicrotask(deliver);
  }
}

class FakeBlePlatform implements BleLinkPlatform {
  final FakeRadio radio;
  final String myAddress;
  void Function(String, int, Uint8List)? _onServerFrame;
  void Function(String, Uint8List)? _onClientFrame;
  void Function(String)? _onClientDisconnected;

  FakeBlePlatform(this.radio, this.myAddress) {
    radio.endpoints[myAddress] = this;
  }

  @override
  Future<int> connect(String address) async {
    if (!radio.linkUp || !radio.endpoints.containsKey(address)) throw StateError('not reachable');
    return radio.att;
  }

  @override
  Future<void> clientSend(String address, List<Uint8List> frames) async {
    final peer = radio.endpoints[address]!;
    for (final f in frames) {
      radio._transmit(() => peer._onServerFrame?.call(myAddress, radio.att, Uint8List.fromList(f)));
    }
  }

  @override
  Future<void> serverSend(String device, List<Uint8List> frames) async {
    final peer = radio.endpoints[device]!;
    for (final f in frames) {
      radio._transmit(() => peer._onClientFrame?.call(myAddress, Uint8List.fromList(f)));
    }
  }

  @override
  Future<void> disconnect(String address) async {}

  @override
  void setCallbacks({
    required void Function(String, int, Uint8List) onServerFrame,
    required void Function(String, Uint8List) onClientFrame,
    required void Function(String) onClientDisconnected,
  }) {
    _onServerFrame = onServerFrame;
    _onClientFrame = onClientFrame;
    _onClientDisconnected = onClientDisconnected;
  }
}

class BleNode {
  final String mac;
  late DatabaseHelper db;
  late NodeIdentity identity;
  late LanSyncService lan;
  late EventFactory factory;
  late PatientRepository repo;
  late BleLink link;
  BleNode(this.mac);

  Future<void> start(String dir, FakeRadio radio) async {
    db = DatabaseHelper.atPath('$dir${Platform.pathSeparator}$mac.db'.replaceAll(':', ''));
    await db.initDatabase();
    identity = NodeIdentity.isolated();
    await identity.init(store: InMemoryIdentityKeyStore());
    lan = LanSyncService.isolated(db: db, identity: identity); // NOTE: no HTTP server started
    link = BleLink(FakeBlePlatform(radio, mac));
    lan.attachBleLink(link);
    factory = EventFactory(db: db, identity: identity);
    repo = PatientRepository(db: db);
  }

  BlePeerTransport to(BleNode other) => BlePeerTransport(link, other.mac);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('framing', () {
    test('split/reassemble round-trips for many sizes and MTUs', () {
      final rnd = Random(7);
      for (final att in [20, 182, 244, 512]) {
        for (final size in [0, 1, 10, att - 9, att, 5000, 150000]) {
          final msg = Uint8List.fromList(List.generate(size, (_) => rnd.nextInt(256)));
          final frames = BleFraming.split(42, msg, att);
          expect(frames.every((f) => f.length <= max(att, BleFraming.headerSize + 1)), isTrue);
          final r = BleReassembler();
          (int, Uint8List)? done;
          for (final f in frames) {
            done = r.add(f) ?? done;
          }
          expect(done, isNotNull, reason: 'att=$att size=$size');
          expect(done!.$1, 42);
          expect(done.$2, msg);
        }
      }
    });

    test('out-of-order and interleaved messages reassemble correctly', () {
      final a = Uint8List.fromList(List.generate(3000, (i) => i % 251));
      final b = Uint8List.fromList(List.generate(2000, (i) => (i * 7) % 253));
      final frames = [...BleFraming.split(1, a, 100), ...BleFraming.split(2, b, 100)]..shuffle(Random(3));
      final r = BleReassembler();
      final got = <int, Uint8List>{};
      for (final f in frames) {
        final d = r.add(f);
        if (d != null) got[d.$1] = d.$2;
      }
      expect(got[1], a);
      expect(got[2], b);
    });

    test('corrupt or foreign frames are ignored', () {
      final r = BleReassembler();
      expect(r.add([1, 2, 3]), isNull);
      expect(r.add(List.filled(20, 9)), isNull); // wrong version
      final f = BleFraming.split(5, [1, 2, 3], 50).single;
      f[7] = 0;
      f[8] = 0; // count 0
      expect(r.add(f), isNull);
    });
  });

  group('sync over Bluetooth only', () {
    late Directory tmp;
    late FakeRadio radio;
    late BleNode a;
    late BleNode b;

    setUp(() async {
      AppSettings().resetForTest();
      tmp = await Directory.systemTemp.createTemp('ps_ble_');
      radio = FakeRadio();
      a = BleNode('AA:AA:AA:AA:AA:01');
      b = BleNode('BB:BB:BB:BB:BB:02');
      await a.start(tmp.path, radio);
      await b.start(tmp.path, radio);
    });

    tearDown(() async {
      await a.db.close();
      await b.db.close();
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('two phones with no shared network exchange records over Bluetooth, no code', () async {
      final pa = await a.repo.createPatient(factory: a.factory);
      await a.factory.record(entityId: pa, eventType: 'TRIAGE_STATUS_CHANGED', payload: {'triage_category': 'RED'});
      final pb = await b.repo.createPatient(factory: b.factory);

      final r = await a.lan.syncVia(a.to(b), expectedPeerNodeId: b.identity.nodeId);
      expect(r.success, isTrue, reason: r.errorMessage);
      expect(r.transport, 'BLUETOOTH');
      expect(r.eventsSent, 2);
      expect(r.eventsReceived, 1);
      expect((await b.repo.load(pa))!.activeTriage, 'RED');
      expect(await a.repo.load(pb), isNotNull);
      expect(radio.framesOnAir, greaterThan(4));
      expect(b.link.framesReceived, greaterThan(0));

      // Second sync: nothing new, no duplicates; B can also initiate in the other direction.
      final r2 = await b.lan.syncVia(b.to(a), expectedPeerNodeId: a.identity.nodeId);
      expect(r2.success, isTrue, reason: r2.errorMessage);
      expect(r2.eventsReceived, 0);
      expect(await a.db.getEventCount(), 3);
      expect(await b.db.getEventCount(), 3);
    });

    test('a large (photo-sized) record crosses the Bluetooth link intact', () async {
      final p = await a.repo.createPatient(factory: a.factory);
      final big = 'x' * 300000;
      await a.factory.record(entityId: p, eventType: 'OBSERVATION_RECORDED', payload: {'text': big, 'source': 'MANUAL_ENTRY'});
      final r = await a.lan.syncVia(a.to(b), expectedPeerNodeId: b.identity.nodeId);
      expect(r.success, isTrue, reason: r.errorMessage);
      expect((await b.repo.load(p))!.notes.single['text'], big);
    });

    test('many records sync in Bluetooth-sized pages', () async {
      final p = await a.repo.createPatient(factory: a.factory);
      for (var i = 0; i < 149; i++) {
        await a.factory.record(entityId: p, eventType: 'VITALS_RECORDED', payload: {'heart_rate': 60 + i % 90});
      }
      final r = await a.lan.syncVia(a.to(b), expectedPeerNodeId: b.identity.nodeId);
      expect(r.success, isTrue, reason: r.errorMessage);
      expect(r.eventsSent, 150);
      expect(await b.db.getEventCount(), 150);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('link dropping mid-transfer keeps the outbox; the next attempt completes', () async {
      final p = await a.repo.createPatient(factory: a.factory);
      await a.factory.record(entityId: p, eventType: 'OBSERVATION_RECORDED', payload: {'text': 'y' * 20000});
      radio.dropAfterFrames = radio.framesOnAir + 30;
      final failed = await a.lan.syncVia(a.to(b), expectedPeerNodeId: b.identity.nodeId);
      expect(failed.success, isFalse);
      expect(await a.db.getOutboxCount(), 2);

      radio.linkUp = true;
      radio.dropAfterFrames = null;
      final ok = await a.lan.syncVia(a.to(b), expectedPeerNodeId: b.identity.nodeId);
      expect(ok.success, isTrue, reason: ok.errorMessage);
      expect(await a.db.getOutboxCount(), 0);
      expect((await b.repo.load(p))!.notes.single['text'], 'y' * 20000);
    });

    test('a blocked phone cannot sync over Bluetooth', () async {
      await a.repo.createPatient(factory: a.factory);
      await b.lan.blockPeer(a.identity.nodeId);
      final r = await a.lan.syncVia(a.to(b), expectedPeerNodeId: b.identity.nodeId);
      expect(r.success, isFalse);
      expect(await b.db.getEventCount(), 0);
    });
  });
}
