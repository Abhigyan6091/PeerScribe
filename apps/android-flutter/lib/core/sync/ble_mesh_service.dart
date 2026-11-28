import 'dart:async';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'mdns_discovery_service.dart';

/// A responder seen via a BLE beacon.
class DiscoveredBlePeer {
  final String nodeId;
  final List<String> ipAddresses; // Wi-Fi / hotspot addresses only (may be empty)
  final int port;
  final int rssi;
  final String? bleAddress; // Bluetooth device address, for the GATT data link
  final DateTime lastSeen;

  DiscoveredBlePeer({
    required this.nodeId,
    required this.ipAddresses,
    required this.port,
    required this.rssi,
    this.bleAddress,
    required this.lastSeen,
  });

  String get ipAddress => ipAddresses.isEmpty ? '' : ipAddresses.first;

  Map<String, dynamic> toJson() => {
        'nodeId': nodeId,
        'ipAddresses': ipAddresses,
        'port': port,
        'rssi': rssi,
        'bleAddress': bleAddress,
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

/// BLE discovery of nearby PeerScribe devices (service UUID 0x5053).
///
/// The beacon (readable GATT characteristic) carries no secrets: node id, port and the
/// device's Wi-Fi/hotspot addresses. Clinical data travels either over Wi-Fi/hotspot (HTTP) or
/// over the BLE GATT data link (see ble_link.dart); the network controller decides.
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
  static String buildBeaconPayload({required String nodeId, required int port, List<String> ipAddresses = const []}) =>
      jsonEncode({'v': 3, 'id': nodeId, 'p': port, 'ips': ipAddresses.take(3).toList()});

  void _installHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    _bleChannel.setMethodCallHandler((call) async {
      if (call.method == 'onDeviceDiscovered') {
        final args = Map<dynamic, dynamic>.from(call.arguments as Map);
        final raw = args['payload'] as String?;
        final rssi = (args['rssi'] as num?)?.toInt() ?? -100;
        if (raw != null) handleBeacon(raw, rssi, bleAddress: args['device'] as String?);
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

  Future<BleStartStatus> startAdvertising({required String localNodeId, required int port, List<String> ipAddresses = const []}) async {
    _installHandler();
    try {
      final res = await _bleChannel.invokeMethod('startAdvertising', {
        'serviceUuid': serviceUuid,
        'payload': buildBeaconPayload(nodeId: localNodeId, port: port, ipAddresses: ipAddresses),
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

  /// Parses one beacon (v3 `ips` list, or v2 single `ip`). Any legacy `pin` field is ignored.
  void handleBeacon(String rawPayload, int rssi, {String? bleAddress}) {
    try {
      final data = jsonDecode(rawPayload) as Map<String, dynamic>;
      final peerId = data['id'];
      if (peerId is! String || peerId.isEmpty) return;
      final ips = <String>[
        ...((data['ips'] as List?)?.whereType<String>() ?? const <String>[]),
        if (data['ip'] is String) data['ip'] as String,
      ].where((ip) => ip.isNotEmpty && ip != '127.0.0.1').toSet().toList();
      final port = (data['p'] as num?)?.toInt() ?? 4322;
      final peer = DiscoveredBlePeer(
          nodeId: peerId, ipAddresses: ips, port: port, rssi: rssi, bleAddress: bleAddress, lastSeen: DateTime.now());
      _discoveredPeers[peerId] = peer;
      _peersController.add(discoveredPeers);
      _sightings.add(peer);

      MdnsDiscoveryService().registerPeer(DiscoveredPeer(
        nodeId: peerId,
        platform: 'ble-responder',
        ipAddress: ips.isEmpty ? '' : ips.first,
        port: port,
        role: 'unknown',
        medium: 'BLE',
        lastSeen: DateTime.now(),
        bleAddress: bleAddress,
        rssi: rssi,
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
