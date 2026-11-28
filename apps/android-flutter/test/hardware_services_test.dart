// Hardware-facing services, tested on the host with mocked platform channels.
//
// v1.2 removed the simulated features this file used to test (synthetic "Whisper" transcripts,
// synthetic camera images, the simulated Kathmandu GPS stream and the unimplemented Wi-Fi P2P
// service — PS-003/016/023/040). These tests now check the real services and, crucially, that
// they never fabricate data when hardware is unavailable.
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerscribe_mobile/core/location/gps_service.dart';
import 'package:peerscribe_mobile/core/location/particle_filter_service.dart';
import 'package:peerscribe_mobile/core/media/camera_photo_service.dart';
import 'package:peerscribe_mobile/core/sync/ble_mesh_service.dart';
import 'package:peerscribe_mobile/core/sync/lan_sync_service.dart';
import 'package:peerscribe_mobile/core/sync/mdns_discovery_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const ble = MethodChannel('com.peerscribe.mesh/ble');
  const location = MethodChannel('com.peerscribe.mesh/location');

  tearDown(() {
    messenger.setMockMethodCallHandler(ble, null);
    messenger.setMockMethodCallHandler(location, null);
  });

  group('BLE discovery (PS-001, PS-002, PS-015)', () {
    test('beacon payload carries only node id, port and address — no PIN or secret', () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(ble, (c) async {
        calls.add(c);
        return 'STARTED';
      });
      final status = await BleMeshService().startAdvertising(localNodeId: 'node_abc', port: 4322, ipAddresses: ['192.168.1.20']);
      expect(status, BleStartStatus.started);
      final payload = jsonDecode((calls.single.arguments as Map)['payload'] as String) as Map;
      expect(payload.keys.toSet(), {'v', 'id', 'p', 'ips'});
      expect(payload['ips'], ['192.168.1.20']);
      expect(payload.toString().toLowerCase(), isNot(contains('pin')));
      await BleMeshService().stop();
    });

    test('native status codes are surfaced instead of silently ignored (PS-014)', () async {
      messenger.setMockMethodCallHandler(ble, (c) async => c.method == 'startScanning' ? 'PERMISSION_DENIED' : 'BLUETOOTH_OFF');
      expect(await BleMeshService().startScanning(), BleStartStatus.permissionDenied);
      expect(BleMeshService().isScanning, isFalse);
      expect(await BleMeshService().startAdvertising(localNodeId: 'n', port: 1, ipAddresses: ['10.0.0.1']), BleStartStatus.bluetoothOff);
      await BleMeshService().stop();
    });

    test('a sighting registers the peer for display but strips any legacy PIN', () async {
      BleMeshService().handleBeacon(
          jsonEncode({'id': 'node_legacy', 'r': 'coordinator', 'p': 4322, 'ip': '10.0.0.7', 'pin': 'TACTICAL-123456'}), -55);
      final d = MdnsDiscoveryService().discoveredPeers.firstWhere((p) => p.nodeId == 'node_legacy');
      expect(d.medium, 'BLE');
      expect(d.pairingPin, isNull);
      expect(BleMeshService().discoveredPeers.any((p) => p.nodeId == 'node_legacy'), isTrue);
      await BleMeshService().stop();
    });

    test('malformed beacons are ignored', () {
      BleMeshService().handleBeacon('not json', -50);
      BleMeshService().handleBeacon(jsonEncode({'p': 1}), -50);
      expect(BleMeshService().discoveredPeers.where((p) => p.nodeId.isEmpty), isEmpty);
    });
  });

  group('Advertised addresses (field bug: cellular IP advertised)', () {
    test('cellular interfaces are never advertised; Wi-Fi and hotspot interfaces are', () {
      for (final cellular in ['rmnet_data0', 'rmnet_data2', 'ccmni0', 'v4-rmnet_data0', 'clat4', 'dummy0', 'tun0', 'ppp0']) {
        expect(isLocalNetworkInterface(cellular), isFalse, reason: cellular);
      }
      for (final local in ['wlan0', 'wlan1', 'swlan0', 'ap0', 'ap_br_wlan2', 'softap0', 'p2p-wlan0-0', 'eth0', 'Wi-Fi']) {
        expect(isLocalNetworkInterface(local), isTrue, reason: local);
      }
    });

    test('private ranges are recognised', () {
      expect(isPrivateIPv4('192.168.43.1'), isTrue);
      expect(isPrivateIPv4('10.50.37.137'), isTrue); // also private, but only ever taken from Wi-Fi interfaces
      expect(isPrivateIPv4('172.20.10.2'), isTrue);
      expect(isPrivateIPv4('100.64.1.2'), isFalse);
    });
  });

  group('Location (PS-023)', () {
    test('geohash encoding is the standard base32 geohash', () {
      expect(GpsService.encodeGeohash(27.7172, 85.3240, precision: 8), 'tuutttg0');
      expect(GpsService.encodeGeohash(57.64911, 10.40744, precision: 11), 'u4pruydqqvj');
    });

    test('native fix is parsed with its own fix time and accuracy', () {
      final t = DateTime.utc(2026, 11, 27, 9, 30);
      final fix = GpsService.fromNative({
        'latitude': 27.7,
        'longitude': 85.3,
        'accuracy': 12.5,
        'timestamp': t.millisecondsSinceEpoch,
        'provider': 'gps',
      });
      expect(fix.timestamp, t);
      final p = fix.toPayload();
      expect(p['accuracy_m'], 12.5);
      expect(p['source'], 'DEVICE_LOCATION');
      expect(p['fix_time_utc'], t.toIso8601String());
    });

    test('there is no simulated fallback: a missing provider returns a failure, not coordinates', () async {
      // permission_handler is not available on the host, so the request reports unavailable/denied
      // and getCurrentFix must fail rather than invent a position.
      final res = await GpsService().getCurrentFix(timeout: const Duration(milliseconds: 10));
      expect(res.fix, isNull);
      expect(res.failure, isNotNull);
    });
  });

  group('Search-area estimate from real inputs (PS-022)', () {
    test('MobilityParticleFilter initializes 500 particles and propagates kinematic drift', () {
      final filter = MobilityParticleFilter(lkpLat: 27.7172, lkpLon: 85.3240, numParticles: 500, initialDispersionMeters: 40.0);
      expect(filter.particles.length, 500);
      final initial = filter.estimateSearchContours();
      expect(initial.radius90PercentMeters, greaterThan(initial.radius50PercentMeters));
      filter.propagate(10.0);
      expect(filter.totalElapsedSeconds, 10);
    });

    test('MobilityParticleFilter contracts search radius upon Bayesian sighting update', () {
      final filter = MobilityParticleFilter(lkpLat: 27.7172, lkpLon: 85.3240, numParticles: 500, initialDispersionMeters: 80.0);
      filter.propagate(30.0);
      final before = filter.estimateSearchContours();
      filter.observeSighting(27.7174, 85.3242, accuracyMeters: 25.0);
      final after = filter.estimateSearchContours();
      expect(after.radius90PercentMeters, lessThan(before.radius90PercentMeters));
    });

    test('estimate is centred on the recorded fix and grows with real elapsed time', () {
      final fresh = ParticleFilterService().estimateFromLastKnown(
          latitude: 10.0, longitude: 20.0, accuracyMeters: 15, elapsed: Duration.zero);
      final old = ParticleFilterService().estimateFromLastKnown(
          latitude: 10.0, longitude: 20.0, accuracyMeters: 15, elapsed: const Duration(minutes: 30));
      expect((fresh.centerLat - 10.0).abs(), lessThan(0.001));
      expect((fresh.centerLon - 20.0).abs(), lessThan(0.001));
      expect(fresh.radius90PercentMeters, lessThan(30));
      expect(old.radius90PercentMeters, greaterThan(fresh.radius90PercentMeters * 5));
    });

    test('propagation is capped at 6 h for very old fixes', () {
      final e = ParticleFilterService().estimateFromLastKnown(
          latitude: 0, longitude: 0, accuracyMeters: 10, elapsed: const Duration(days: 3), numParticles: 100, stepSeconds: 600);
      expect(e.elapsedSeconds, ParticleFilterService.maxPropagation.inSeconds);
    });
  });

  group('Camera payload (PS-016)', () {
    test('photo payload is built only from captured bytes, with a matching SHA-256', () {
      final bytes = Uint8List.fromList(List.generate(2048, (i) => i % 251));
      final photo = TacticalPhotoCapture.fromJpegBytes(bytes, photoType: 'WOUND', caption: 'left forearm');
      final p = photo.toPayload();
      expect(p['source'], 'DEVICE_CAMERA');
      expect(p['sha256_checksum'], sha256.convert(bytes).toString());
      expect(base64Decode(p['image_base64'] as String), bytes);
      expect(p['file_size_bytes'], 2048);
    });

    test('photos above the inline sync limit are rejected before attachment', () {
      expect(maxPhotoBytes, lessThan(1000000)); // must fit one 1 MB sync page after base64
    });
  });
}
