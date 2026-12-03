// Field report (v1.2.2, two phones): auto sync kept failing with "CONNECT_FAILED, connect timeout"
// to devices last synced 4 days ago (140+ failed attempts), and with "device not reachable" to
// the phone that was actually nearby. Cause: every known device was dialled every tick using its
// stored Bluetooth address (Android rotates those), each attempt blocking the radio for 15 s,
// and both phones of a pair dialled each other over Bluetooth at the same time.
// These tests pin the fixed behaviour. Times are shown in the phone's local time, not UTC.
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
import 'package:peerscribe_mobile/ui/widgets/format.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const lowId = 'node_000000000000000000000000'; // sorts before any real id: that phone dials
const highId = 'node_ffffffffffffffffffffffff'; // sorts after any real id: we dial

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory tmp;
  final nc = NetworkController();

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ps_stale_');
    final db = DatabaseHelper();
    await db.close();
    db.setDatabasePath('${tmp.path}${Platform.pathSeparator}s.db');
    await db.initDatabase();
    await NodeIdentity().init(store: InMemoryIdentityKeyStore());
    LanSyncService().clearNodeIdOverride();
    AppSettings().resetForTest(mode: DutyMode.field);
    await nc.start();
    await PatientRepository().createPatient(); // something waiting to send
  });

  tearDown(() async {
    await nc.stop();
    await DatabaseHelper().close();
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  void beacon(String id, {String ble = 'AA:BB:CC:DD:EE:01'}) =>
      BleMeshService().handleBeacon(jsonEncode({'v': 3, 'id': id, 'p': 47321, 'ips': <String>[]}), -55, bleAddress: ble);

  Future<int> failures(String id) async => (await DatabaseHelper().getPeer(id))?['retry_count'] as int? ?? 0;

  test('a known device that is not nearby is never dialled and gains no failed attempts', () async {
    await LanSyncService().allowPeer(highId, bleAddress: 'AA:BB:CC:DD:EE:99'); // address from days ago
    for (var i = 0; i < 3; i++) {
      await nc.tick();
    }
    expect(nc.isNearby(highId), isFalse);
    expect(nc.syncLog, isEmpty, reason: 'no attempt, so nothing can fail');
    expect(await failures(highId), 0);
    expect(await nc.transportsFor(highId, probeWifi: false), isEmpty,
        reason: 'a stored Bluetooth address is not used: Android rotates it');
  });

  test('a nearby device is dialled with the address from its latest beacon', () async {
    await LanSyncService().allowPeer(highId, bleAddress: 'AA:BB:CC:DD:EE:99');
    beacon(highId, ble: 'AA:BB:CC:DD:EE:01');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(nc.isNearby(highId), isTrue);
    final t = await nc.transportsFor(highId, probeWifi: false);
    expect(t.map((e) => e.key), ['ble://AA:BB:CC:DD:EE:01']);
    // We have the smaller id, so we dial over Bluetooth (no radio in the test: the attempt fails).
    await nc.tick();
    expect(nc.syncLog.where((e) => e.peerNodeId == highId && e.transport == 'BLUETOOTH'), isNotEmpty);
  });

  test('a device that has gone out of range stops being dialled', () async {
    beacon(highId);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    nc.ageSightingForTest(highId, NetworkController.nearbyWindow + const Duration(seconds: 5));
    final before = nc.syncLog.length;
    await nc.tick();
    expect(nc.isNearby(highId), isFalse);
    expect(nc.syncLog.length, before);
    expect(await nc.transportsFor(highId, probeWifi: false), isEmpty);
  });

  test('over Bluetooth only one phone of a pair dials: the larger id waits for the smaller', () async {
    await LanSyncService().allowPeer(lowId);
    await DatabaseHelper().updatePeerFields(lowId, {'last_sync_utc': DateTime.now().toUtc().toIso8601String()});
    beacon(lowId);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await nc.tick();
    expect(nc.syncLog.where((e) => e.peerNodeId == lowId), isEmpty,
        reason: 'the other phone dials; dialling back at the same time makes Android time both out');
  });

  test('the larger id still dials if the pair has not synced for a while', () async {
    await LanSyncService().allowPeer(lowId);
    await DatabaseHelper().updatePeerFields(lowId, {
      'last_sync_utc': DateTime.now().toUtc().subtract(NetworkController.bleYieldWindow * 2).toIso8601String(),
    });
    beacon(lowId);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await nc.tick();
    expect(nc.syncLog.where((e) => e.peerNodeId == lowId), isNotEmpty);
  });

  test('a device coming back into range starts fresh: old failed attempts are cleared', () async {
    await LanSyncService().allowPeer(highId);
    await DatabaseHelper().updatePeerFields(highId, {
      'retry_count': 146,
      'next_retry_utc': DateTime.now().toUtc().add(const Duration(minutes: 2)).toIso8601String(),
    });
    final seen = nc.syncResults.first.timeout(const Duration(seconds: 25), onTimeout: () => throw 'not dialled');
    beacon(highId);
    await seen; // dialled at once, not after the old back-off
    expect(nc.syncLog.where((e) => e.peerNodeId == highId), isNotEmpty);
    expect(await failures(highId), lessThanOrEqualTo(1), reason: 'only failures since it came back count');
  });

  test('"Sync all now" style manual sync of a device that is away reports "Not nearby", not a connect error', () async {
    await LanSyncService().allowPeer(highId, bleAddress: 'AA:BB:CC:DD:EE:99');
    await nc.syncNow(highId);
    expect(nc.syncLog.first.message, contains('Not nearby'));
    expect(await failures(highId), 0);
  });

  group('times are shown in the phone\'s local time', () {
    test('local date-time, 12-hour, no UTC label', () {
      const iso = '2026-12-02T04:44:05Z';
      final l = DateTime.parse(iso).toLocal();
      final h = l.hour % 12 == 0 ? 12 : l.hour % 12;
      final expected = '${l.day.toString().padLeft(2, '0')} '
          '${const ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'][l.month - 1]} '
          '${l.year}, $h:${l.minute.toString().padLeft(2, '0')} ${l.hour < 12 ? 'AM' : 'PM'}';
      expect(formatLocalDateTime(iso), expected);
      expect(formatLocalDateTime(iso), isNot(contains('UTC')));
      expect(formatLocalTime(iso), '$h:${l.minute.toString().padLeft(2, '0')} ${l.hour < 12 ? 'AM' : 'PM'}');
      if (l.timeZoneOffset == const Duration(hours: 5, minutes: 30)) {
        expect(formatLocalDateTime(iso), '02 Dec 2026, 10:14 AM'); // IST, e.g. Chhattisgarh
      }
    });

    test('malformed values are still shown as unknown (PS-019)', () {
      expect(formatLocalDateTime('2026-12-02'), 'unknown time');
      expect(formatLocalDateTime(null), 'unknown time');
      expect(formatLocalTime('garbage'), '--:--');
    });

    test('sync log clock uses local time with seconds', () {
      final t = DateTime(2026, 12, 2, 22, 9, 13);
      expect(formatClock(t), '10:09:13 PM');
      expect(formatClock(DateTime(2026, 12, 2, 0, 5, 0)), '12:05:00 AM');
    });
  });
}
