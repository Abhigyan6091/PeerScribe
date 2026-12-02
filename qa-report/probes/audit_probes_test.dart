// QA audit probes — black-box checks of PeerScribe Flutter logic.
// Lives outside the app's lib/ and test/ folders; it does not modify application code.
// Run from apps/android-flutter:
//   flutter test ../../qa-report/probes/audit_probes_test.dart --reporter expanded
//
// Each test asserts the *observed* (buggy) behaviour so the suite passes while the bug
// exists, and prints what the expected behaviour should be. When a bug is fixed the
// matching probe fails — that is the signal to promote it to a real regression test.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:peerscribe_mobile/core/clinical/patient_projection.dart';
import 'package:peerscribe_mobile/core/clinical/start_triage_engine.dart';
import 'package:peerscribe_mobile/core/protocol/event_model.dart';
import 'package:peerscribe_mobile/core/storage/database_helper.dart';
import 'package:peerscribe_mobile/core/sync/ble_mesh_service.dart';
import 'package:peerscribe_mobile/core/sync/lan_sync_service.dart';
import 'package:peerscribe_mobile/core/sync/mdns_discovery_service.dart';
import 'package:peerscribe_mobile/core/ai/offline_whisper_service.dart';

int _seq = 0;
PeerScribeEvent ev(String type, Map<String, dynamic> payload,
    {String actor = 'node_mobile_flutter', String? role, String entity = 'pt_1'}) {
  _seq++;
  return PeerScribeEvent(
    eventId: 'evt_probe_$_seq',
    operationId: 'OP_MOBILE_TACTICAL_01',
    entityId: entity,
    eventType: type,
    actorId: actor,
    actorRole: role,
    actorSequence: _seq,
    lamportTimestamp: _seq,
    occurredAtUtc: DateTime.utc(2026, 11, 27, 10, 0, _seq).toIso8601String(),
    payload: payload,
  );
}

void log(String s) => print('[PROBE] $s');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // flutter_test installs a fake HttpClient that answers 400 to everything; use real sockets.
  HttpOverrides.global = null;
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  group('Clinical projection', () {
    test('P01 same medic re-triages GREEN -> RED: patient shown as UNASSESSED, no RESOLVE flag', () {
      final events = [
        ev('PATIENT_CREATED', {'ephemeral_id': 'TAG-1037'}),
        ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'GREEN'}),
        ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'RED'}),
      ];
      final p = ProjectedPatient.project(events)!;
      log('P01 activeTriage=${p.activeTriage} label="${p.triageDisplayLabel}" '
          'divergenceFlags=${p.divergenceFlags.length} (expected activeTriage=RED)');
      expect(p.activeTriage, 'UNASSESSED');
      expect(p.divergenceFlags, isEmpty); // => dossier shows no RESOLVE banner
    });

    test('P02 after one DIVERGENCE_RESOLVED, later re-triage is ignored forever', () {
      final events = [
        ev('PATIENT_CREATED', {'ephemeral_id': 'TAG-1074'}),
        ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'GREEN'}),
        ev('DIVERGENCE_RESOLVED', {'resolved_category': 'YELLOW'}),
        ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'BLACK'}),
      ];
      final p = ProjectedPatient.project(events)!;
      log('P02 activeTriage=${p.activeTriage} after later BLACK triage (expected BLACK or new divergence)');
      expect(p.activeTriage, 'YELLOW');
    });

    test('P03 observation text written by dossier ("observation" key) is dropped by projection ("text" key)', () {
      final events = [
        ev('PATIENT_CREATED', {'ephemeral_id': 'TAG-1111'}),
        // exact payload shape written by casualty_dossier.dart _recordClinicalObservation
        ev('OBSERVATION_RECORDED', {
          'observation': 'Resp 32, radial pulse absent',
          'source': 'VOICE_DICTATION_ASR',
          'transcriptionConfidence': 0.98,
        }),
      ];
      final p = ProjectedPatient.project(events)!;
      log('P03 notes=${p.notes} (expected text "Resp 32, radial pulse absent")');
      expect(p.notes.single['text'], '');
    });
  });

  group('START triage', () {
    test('P04 non-breathing patient goes straight to BLACK when airway step not offered by UI', () {
      // casualty_dossier.dart never passes airwayRepositionedBreathing
      final r = StartTriageEngine.evaluateStart(
          canWalk: false, breathing: false, respirationRate: 24);
      log('P04 category=${r['category']} (UI has no "reposition airway" question)');
      expect(r['category'], 'BLACK');
    });

    test('P05 UI hard-codes respirationRate=24: RR>30 or <10 can never trigger RED', () {
      // Every UI submission uses respRate=24 regardless of the real patient.
      final r = StartTriageEngine.evaluateStart(
          canWalk: false, breathing: true, respirationRate: 24,
          radialPulsePresent: true, followsSimpleCommands: true);
      log('P05 category=${r['category']} for a patient the UI cannot mark as RR 36');
      expect(r['category'], 'YELLOW');
      expect(StartTriageEngine.evaluateStart(canWalk: false, breathing: true, respirationRate: 36)['category'], 'RED');
    });
  });

  group('Event validation / RBAC', () {
    test('P06 photo event role "MEDICALRESPONDER" (from enum.name.toUpperCase()) is rejected by peers', () {
      final e = ev('PHOTO_ATTACHED', {'photo_id': 'x'},
          role: ResponderRole.medicalResponder.name.toUpperCase());
      final errors = e.validate();
      log('P06 role=${e.actorRole} errors=$errors');
      expect(errors, isNotEmpty);
    });

    test('P07 TRIAGE event with no actor_role bypasses RBAC validation entirely', () {
      final e = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'BLACK'}, actor: 'anyone');
      log('P07 errors=${e.validate()} (role-less triage accepted)');
      expect(e.validate(), isEmpty);
    });

    test('P18 peer event with date-only occurred_at_utc passes validation, then breaks home-list substring(11,16)', () {
      final e = ev('PATIENT_CREATED', {'ephemeral_id': 'TAG-X'});
      final bad = PeerScribeEvent.fromMap({...e.toMap(), 'occurred_at_utc': '2026-11-27'});
      log('P18 validate()=${bad.validate()}');
      expect(bad.validate(), isEmpty);
      final p = ProjectedPatient.project([bad])!;
      expect(() => p.updatedAtUtc.substring(11, 16), throwsRangeError); // home_screen.dart list subtitle
    });

    test('P08 PARTICIPANT-only device can still emit triage by omitting role (no signature check)', () {
      final forged = ev('DIVERGENCE_RESOLVED', {'resolved_category': 'GREEN'}, actor: 'attacker');
      expect(forged.validate(), isEmpty);
    });
  });

  group('Identity', () {
    test('P09 casualty tag derives only from local event count -> two phones generate identical tags', () {
      String tag(int n) => 'TAG-${1000 + (n * 37) % 9000}'; // home_screen.dart formula
      log('P09 phone A first casualty=${tag(0)}, phone B first casualty=${tag(0)}');
      expect(tag(0), tag(0));
      expect(tag(5), tag(9005));
    });

    test('P10 LanSyncService default nodeId is a constant shared by every install', () {
      log('P10 nodeId=${LanSyncService().nodeId}');
      expect(LanSyncService().nodeId, 'node_mobile_flutter');
    });
  });

  group('AI speech-to-triage', () {
    test('P11 "Whisper" returns the same hard-coded transcript for any non-silent audio', () async {
      final a = Float32List(32000);
      final b = Float32List(32000);
      for (var i = 0; i < a.length; i++) {
        a[i] = 0.4 * ((i % 40) < 20 ? 1 : -1); // square wave
        b[i] = 0.3 * ((i % 7) / 7.0 - 0.5);      // saw wave
      }
      final ra = await OfflineWhisperService().transcribeAudioSamples(a);
      final rb = await OfflineWhisperService().transcribeAudioSamples(b);
      log('P11 A="${ra.transcript}" conf=${ra.confidence}');
      log('P11 B="${rb.transcript}" conf=${rb.confidence}');
      expect(ra.transcript, rb.transcript);
      expect(ra.transcript, contains('respiratory rate 28'));
    });
  });

  group('BLE beacon and auto-sync', () {
    const ble = MethodChannel('com.peerscribe.mesh/ble');
    final calls = <MethodCall>[];

    setUp(() {
      calls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ble, (c) async {
        calls.add(c);
        return true;
      });
    });

    test('P12 BLE advertisement payload (readable by any nearby GATT client) contains the pairing PIN', () async {
      await BleMeshService().startAdvertising(
          localNodeId: 'node_mobile_flutter',
          localRole: ResponderRole.medicalResponder,
          geohash: 'u15ek200',
          port: 4322,
          pairingPin: 'TACTICAL-123456',
          ipAddress: '192.168.1.20');
      final adv = calls.firstWhere((c) => c.method == 'startAdvertising');
      final payload = jsonDecode((adv.arguments as Map)['payload'] as String) as Map;
      log('P12 advertised payload=$payload');
      expect(payload['pin'], 'TACTICAL-123456');
      await BleMeshService().stop();
    });

    test('P13 a BLE beacon from an unknown device triggers an automatic outbound pairing attempt to its IP', () async {
      final rogue = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final hits = <String>[];
      rogue.listen((req) async {
        hits.add('${req.method} ${req.uri.path}');
        req.response.statusCode = 500;
        await req.response.close();
      });

      await BleMeshService().startScanning(autoSyncOnDiscovery: true);
      final beacon = jsonEncode({
        'id': 'rogue_${DateTime.now().millisecondsSinceEpoch}',
        'r': 'coordinator', 'g': 'u15ek200',
        'p': rogue.port, 'ip': '127.0.0.1', 'pin': 'ATTACKER-PIN'});
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
              'com.peerscribe.mesh/ble',
              const StandardMethodCodec().encodeMethodCall(
                  MethodCall('onDeviceDiscovered', {'payload': beacon, 'rssi': -40})),
              (_) {});
      await Future<void>.delayed(const Duration(seconds: 2));
      log('P13 rogue server received: $hits (no user action taken)');
      expect(hits, contains('POST /api/v1/sync/pair-init'));
      await BleMeshService().stop();
      await rogue.close(force: true);
    });
  });

  group('mDNS / UDP discovery', () {
    test('P14 peer announcing the shared default nodeId is ignored as "self"', () async {
      final mdns = MdnsDiscoveryService();
      await mdns.startDiscovery(localNodeId: 'node_mobile_flutter', localPort: 4322, pairingPin: '');
      final sender = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      sender.broadcastEnabled = true;
      void announce(String id) => sender.send(
          utf8.encode(jsonEncode({'type': 'PEERSCRIBE_MDNS_ANNOUNCE', 'nodeId': id, 'ip': '10.0.0.9', 'port': 4322})),
          InternetAddress.loopbackIPv4, MdnsDiscoveryService.broadcastFallbackPort);
      announce('node_mobile_flutter'); // a second, real phone
      announce('node_laptop_x');       // a differently named node
      await Future<void>.delayed(const Duration(seconds: 1));
      final ids = mdns.discoveredPeers.map((p) => p.nodeId).toList();
      log('P14 discovered=$ids (second phone "node_mobile_flutter" missing)');
      expect(ids, isNot(contains('node_mobile_flutter')));
      sender.close();
      await mdns.stop();
    }, skip: !Platform.isWindows && !Platform.isLinux && !Platform.isMacOS);
  });

  group('Pairing PIN lifecycle (production defaults, no setPairingPin)', () {
    late Directory tmp;
    setUpAll(() async {
      tmp = await Directory.systemTemp.createTemp('ps_probe_');
      DatabaseHelper().setDatabasePath('${tmp.path}${Platform.pathSeparator}probe.db');
      await DatabaseHelper().initDatabase();
    });

    test('P15 the only PIN expires 60 s after the service is created and no UI can issue a new one', () async {
      final svc = LanSyncService();
      final port = await svc.startServer(port: 0);
      final before = svc.pairingPin;
      log('P15 PIN at start="$before" active=${svc.isPinActive()}');
      await Future<void>.delayed(const Duration(seconds: 62));
      log('P15 PIN after 62 s="${svc.pairingPin}" active=${svc.isPinActive()}');
      expect(svc.pairingPin, '');
      Object? err;
      try {
        await svc.pairWithPeer('127.0.0.1:$port', before);
      } catch (e) {
        err = e;
      }
      log('P15 pairing with the shown PIN after expiry -> $err');
      expect(err.toString(), contains('401'));
      await svc.stopServer();
    }, timeout: const Timeout(Duration(seconds: 120)));
  });
}
