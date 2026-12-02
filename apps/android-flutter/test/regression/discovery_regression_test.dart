// Discovery must never trigger sync with unknown devices (PS-002, audit probes P13/P16), while
// an authorized peer that is seen on the network is synced automatically (PS-024).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerscribe_mobile/core/clinical/patient_repository.dart';
import 'package:peerscribe_mobile/core/identity/node_identity.dart';
import 'package:peerscribe_mobile/core/settings/app_settings.dart';
import 'package:peerscribe_mobile/core/storage/database_helper.dart';
import 'package:peerscribe_mobile/core/sync/ble_mesh_service.dart';
import 'package:peerscribe_mobile/core/sync/lan_sync_service.dart';
import 'package:peerscribe_mobile/core/sync/network_controller.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ps_disc_');
    final db = DatabaseHelper();
    await db.close();
    db.setDatabasePath('${tmp.path}${Platform.pathSeparator}d.db');
    await db.initDatabase();
    await NodeIdentity().init(store: InMemoryIdentityKeyStore());
    LanSyncService().clearNodeIdOverride();
    AppSettings().resetForTest(mode: DutyMode.field);
    await NetworkController().start();
  });

  tearDown(() async {
    await NetworkController().stop();
    await DatabaseHelper().close();
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('with auto-connect OFF, a beacon from an unknown device causes zero outbound requests', () async {
    AppSettings().resetForTest(mode: DutyMode.field, autoConnect: false);
    await PatientRepository().createPatient();
    final rogue = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final hits = <String>[];
    rogue.listen((r) async {
      hits.add('${r.method} ${r.uri.path}');
      r.response.statusCode = 500;
      await r.response.close();
    });

    BleMeshService().handleBeacon(
        jsonEncode({'v': 2, 'id': 'node_rogue00000000000000000', 'p': rogue.port, 'ip': '127.0.0.1', 'pin': 'ATTACKER'}), -40);
    BleMeshService().handleBeacon(
        jsonEncode({'v': 2, 'id': 'node_rogue00000000000000000', 'p': rogue.port, 'ip': '10.255.255.1'}), -40);
    await Future<void>.delayed(const Duration(seconds: 2));
    await NetworkController().tick();

    expect(hits, isEmpty);
    expect(await DatabaseHelper().getOutboxCount(), 1);
    await rogue.close(force: true);
  });

  test('an AUTHORIZED peer seen via BLE is synced automatically, no user action', () async {
    // Peer B: an independent node with its own database and identity.
    final dbB = DatabaseHelper.atPath('${tmp.path}${Platform.pathSeparator}peer_b.db');
    await dbB.initDatabase();
    final idB = NodeIdentity.isolated();
    await idB.init(store: InMemoryIdentityKeyStore());
    final b = LanSyncService.isolated(db: dbB, identity: idB);
    final portB = await b.startServer(port: 0);
    try {
      // Pair once (explicit user action), then create new data afterwards.
      final paired = await LanSyncService().syncWithPeer('127.0.0.1:$portB', pairingPin: b.generatePairingCode());
      expect(paired.success, isTrue, reason: paired.errorMessage);
      final p = await PatientRepository().createPatient();
      await DatabaseHelper().updatePeerFields(idB.nodeId, {'next_retry_utc': null});

      // Beacons advertising loopback are ignored by design; advertise this host's LAN address.
      final ips = await LanSyncService().getLocalIpAddresses();
      if (ips.isEmpty) {
        markTestSkipped('No non-loopback IPv4 interface on this host');
        return;
      }
      final done = NetworkController().syncResults.firstWhere((r) => r.peerNodeId == idB.nodeId);
      BleMeshService().handleBeacon(jsonEncode({'v': 2, 'id': idB.nodeId, 'p': portB, 'ip': ips.first}), -50);
      final r = await done.timeout(const Duration(seconds: 15));
      expect(r.success, isTrue, reason: r.errorMessage);
      expect(await dbB.getEventsForPatient(p), isNotEmpty);
    } finally {
      await b.stopServer();
      await dbB.close();
    }
  });

  test('auto-connect ON: a never-seen PeerScribe phone is connected and synced automatically, no code', () async {
    final dbB = DatabaseHelper.atPath('${tmp.path}${Platform.pathSeparator}stranger_b.db');
    await dbB.initDatabase();
    final idB = NodeIdentity.isolated();
    await idB.init(store: InMemoryIdentityKeyStore());
    final b = LanSyncService.isolated(db: dbB, identity: idB);
    final portB = await b.startServer(port: 0);
    final ips = await LanSyncService().getLocalIpAddresses();
    if (ips.isEmpty) {
      markTestSkipped('No Wi-Fi/Ethernet IPv4 interface on this host');
      return;
    }
    NetworkController().tieBreakWait = Duration.zero;
    try {
      final p = await PatientRepository().createPatient();
      final done = NetworkController().syncResults.firstWhere((r) => r.peerNodeId == idB.nodeId);
      BleMeshService().handleBeacon(jsonEncode({'v': 3, 'id': idB.nodeId, 'p': portB, 'ips': [ips.first]}), -50);
      final r = await done.timeout(const Duration(seconds: 15));
      expect(r.success, isTrue, reason: r.errorMessage);
      expect(r.transport, 'WIFI');
      expect(await dbB.getEventsForPatient(p), isNotEmpty);
      expect(NetworkController().syncLog.first.success, isTrue);
    } finally {
      NetworkController().tieBreakWait = const Duration(seconds: 25);
      await b.stopServer();
      await dbB.close();
    }
  });

  test('DORMANT stops the sync server and discovery; FIELD restarts them (PS-026)', () async {
    expect(LanSyncService().isListening, isTrue);
    await AppSettings().setMode(DutyMode.dormant);
    await NetworkController().applyMode();
    expect(LanSyncService().isListening, isFalse);
    expect(NetworkController().isRunning, isFalse);
    expect(LanSyncService().pairingPin, isEmpty);
    await AppSettings().setMode(DutyMode.field);
    await NetworkController().applyMode();
    expect(LanSyncService().isListening, isTrue);
  });

  test('backoff grows exponentially with jitter and is capped', () {
    final nc = NetworkController();
    for (var f = 0; f < 15; f++) {
      final d = nc.backoffFor(f);
      expect(d, lessThanOrEqualTo(NetworkController.maxBackoff));
      expect(d.inMilliseconds, greaterThan(0));
    }
    expect(nc.backoffFor(0), lessThanOrEqualTo(NetworkController.baseBackoff));
    expect(nc.backoffFor(12).inSeconds, greaterThanOrEqualTo(NetworkController.maxBackoff.inSeconds ~/ 2));
  });
}
