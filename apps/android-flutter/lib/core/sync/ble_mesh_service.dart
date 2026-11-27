import 'dart:async';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'mdns_discovery_service.dart';

/// A responder seen via a BLE beacon.
class DiscoveredBlePeer {
  final String nodeId;
  final String ipAddress;
  final int port;
  final int rssi;
  final DateTime lastSeen;

  DiscoveredBlePeer({
    required this.nodeId,
    required this.ipAddress,
    required this.port,
    required this.rssi,
    required this.lastSeen,
  });

  Map<String, dynamic> toJson() => {
        'nodeId': nodeId,
        'ipAddress': ipAddress,
        'port': port,
        'rssi': rssi,
        'lastSeen': lastSeen.toIso8601String(),
      };
}

/// Result of a native BLE start request.
enum BleStartStatus { started, bluetoothOff, unsupported, permissionDenied, unavailable }

BleStartStatus _parseStatus(Object? raw) {
  if (raw == true) return BleStartStatus.started;
  switch (raw) {
    case 'STARTED':
      return BleStartStatus.started;
    case 'BLUETOOTH_OFF':
      return BleStartStatus.bluetoothOff;
    case 'UNSUPPORTED':
      return BleStartStatus.unsupported;
    case 'PERMISSION_DENIED':
      return BleStartStatus.permissionDenied;
    default:
      return BleStartStatus.unavailable;
  }
}

/// BLE **discovery** of nearby PeerScribe devices (service UUID 0x5053).
///
/// Scope (PS-015): BLE is used only to find nearby devices and learn the IP address/port at
/// which they can be reached. Clinical data is never carried over BLE; it is exchanged over the
/// authenticated LAN channel (Wi-Fi or hotspot). The beacon contains no secrets (PS-001), and
/// discovering a beacon never triggers synchronization by itself (PS-002): the network
/// controller syncs only with peers already authorized on this device.
class BleMeshService {
  static final BleMeshService _instance = BleMeshService._internal();
  factory BleMeshService() => _instance;
  BleMeshService._internal();

  static const String serviceUuid = '00005053-0000-1000-8000-00805F9B34FB';
  static const MethodChannel _bleChannel = MethodChannel('com.peerscribe.mesh/ble');

  bool _isAdvertising = false;
  bool _isScanning = false;
  BleStartStatus? lastAdvertiseStatus;
  BleStartStatus? lastScanStatus;
  Timer? _scanPruneTimer;
  bool _handlerInstalled = false;

  final Map<String, DiscoveredBlePeer> _discoveredPeers = {};
  final StreamController<List<DiscoveredBlePeer>> _peersController = StreamController<List<DiscoveredBlePeer>>.broadcast();
  final StreamController<DiscoveredBlePeer> _sightings = StreamController<DiscoveredBlePeer>.broadcast();
  final StreamController<String> _adapterState = StreamController<String>.broadcast();

  Stream<List<DiscoveredBlePeer>> get discoveredPeersStream => _peersController.stream;
  /// Every beacon sighting (including repeated ones), for reconnection logic.
  Stream<DiscoveredBlePeer> get sightings => _sightings.stream;
  /// 'ON' / 'OFF' adapter state changes reported by the native side.
  Stream<String> get adapterState => _adapterState.stream;
  List<DiscoveredBlePeer> get discoveredPeers => _discoveredPeers.values.toList();
  bool get isAdvertising => _isAdvertising;
  bool get isScanning => _isScanning;

  /// Builds the beacon payload. Exposed for tests: it must never contain secrets.
  static String buildBeaconPayload({required String nodeId, required int port, required String ipAddress}) =>
      jsonEncode({'v': 2, 'id': nodeId, 'p': port, 'ip': ipAddress});

  void _installHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _bleChannel.setMethodCallHandler((call) async {
      if (call.method == 'onDeviceDiscovered') {
        final args = Map<dynamic, dynamic>.from(call.arguments as Map);
        final raw = args['payload'] as String?;
        final rssi = (args['rssi'] as num?)?.toInt() ?? -100;
        if (raw != null) handleBeacon(raw, rssi);
      } else if (call.method == 'onAdapterStateChanged') {
        final state = call.arguments?.toString() ?? 'UNKNOWN';
        if (state == 'OFF') {
          _isAdvertising = false;
          _isScanning = false;
        }
        _adapterState.add(state);
      }
    });
  }

  Future<BleStartStatus> startAdvertising({required String localNodeId, required int port, required String ipAddress}) async {
    _installHandler();
    try {
      final res = await _bleChannel.invokeMethod('startAdvertising', {
        'serviceUuid': serviceUuid,
        'payload': buildBeaconPayload(nodeId: localNodeId, port: port, ipAddress: ipAddress),
      });
      lastAdvertiseStatus = _parseStatus(res);
    } on MissingPluginException {
      lastAdvertiseStatus = BleStartStatus.unavailable;
    } catch (_) {
      lastAdvertiseStatus = BleStartStatus.unavailable;
    }
    _isAdvertising = lastAdvertiseStatus == BleStartStatus.started;
    return lastAdvertiseStatus!;
  }

  Future<BleStartStatus> startScanning() async {
    _installHandler();
    try {
      final res = await _bleChannel.invokeMethod('startScanning', {'serviceUuid': serviceUuid});
      lastScanStatus = _parseStatus(res);
    } on MissingPluginException {
      lastScanStatus = BleStartStatus.unavailable;
    } catch (_) {
      lastScanStatus = BleStartStatus.unavailable;
    }
    _isScanning = lastScanStatus == BleStartStatus.started;
    _scanPruneTimer ??= Timer.periodic(const Duration(seconds: 15), (_) {
      final cutoff = DateTime.now().subtract(const Duration(seconds: 60));
      final before = _discoveredPeers.length;
      _discoveredPeers.removeWhere((_, peer) => peer.lastSeen.isBefore(cutoff));
      if (before != _discoveredPeers.length) _peersController.add(discoveredPeers);
    });
    return lastScanStatus!;
  }

  /// Parses one beacon. Malformed or secret-bearing legacy beacons are accepted only for their
  /// address fields; any `pin` they carry is ignored.
  void handleBeacon(String rawPayload, int rssi) {
    try {
      final data = jsonDecode(rawPayload) as Map<String, dynamic>;
      final peerId = data['id'];
      if (peerId is! String || peerId.isEmpty) return;
      final ip = data['ip'] as String? ?? '';
      final port = (data['p'] as num?)?.toInt() ?? 4322;
      if (ip.isEmpty || ip == '127.0.0.1') {
        // A peer with no reachable IP cannot be synced with; still show it as seen.
      }
      final peer = DiscoveredBlePeer(nodeId: peerId, ipAddress: ip, port: port, rssi: rssi, lastSeen: DateTime.now());
      _discoveredPeers[peerId] = peer;
      _peersController.add(discoveredPeers);
      _sightings.add(peer);

      MdnsDiscoveryService().registerPeer(DiscoveredPeer(
        nodeId: peerId,
        platform: 'ble-responder',
        ipAddress: ip,
        port: port,
        role: 'unknown',
        medium: 'BLE',
        lastSeen: DateTime.now(),
      ));
    } catch (_) {}
  }

  Future<void> stop() async {
    _isAdvertising = false;
    _isScanning = false;
    _scanPruneTimer?.cancel();
    _scanPruneTimer = null;
    _discoveredPeers.clear();
    _peersController.add(const []);
    try {
      await _bleChannel.invokeMethod('stopAdvertising');
    } catch (_) {}
    try {
      await _bleChannel.invokeMethod('stopScanning');
    } catch (_) {}
  }
}
