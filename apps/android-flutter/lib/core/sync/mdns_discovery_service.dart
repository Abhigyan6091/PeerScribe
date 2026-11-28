import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';

/// Model representing a peer discovered via mDNS or subnet broadcast.
class DiscoveredPeer {
  final String nodeId;
  final String platform;
  final String ipAddress;
  final int port;
  final String role;
  final bool requiresPairing;
  final String? pairingPin;
  final String medium; // 'mDNS' | 'UDP_BROADCAST' | 'BLE'
  final DateTime lastSeen;
  final String? bleAddress;
  final int? rssi;

  DiscoveredPeer({
    required this.nodeId,
    required this.platform,
    required this.ipAddress,
    required this.port,
    required this.role,
    this.requiresPairing = true,
    this.pairingPin,
    this.medium = 'mDNS',
    required this.lastSeen,
    this.bleAddress,
    this.rssi,
  });

  String get endpoint => 'http://$ipAddress:$port';

  Map<String, dynamic> toJson() => {
    'nodeId': nodeId,
    'platform': platform,
    'ipAddress': ipAddress,
    'port': port,
    'role': role,
    'requiresPairing': requiresPairing,
    'pairingPin': pairingPin,
    'medium': medium,
    'endpoint': endpoint,
    'lastSeen': lastSeen.toIso8601String(),
  };

  factory DiscoveredPeer.fromJson(Map<String, dynamic> json, String sourceAddress, {String medium = 'mDNS'}) {
    return DiscoveredPeer(
      nodeId: json['nodeId']?.toString() ?? 'node_unknown',
      platform: json['platform']?.toString() ?? 'android',
      // The datagram's source address is the one that actually reached us.
      ipAddress: sourceAddress,
      port: (json['port'] as num?)?.toInt() ?? 4322,
      role: json['role']?.toString() ?? 'medicalResponder',
      requiresPairing: json['requiresPairing'] != false,
      // Any pairing secret in a received announcement is ignored (PS-001).
      medium: medium,
      lastSeen: DateTime.now(),
    );
  }
}

/// LAN peer discovery over UDP (PS-030).
///
/// Note: despite the historical class name this is NOT RFC 6762 mDNS/DNS-SD. It sends small
/// JSON announcements to 224.0.0.251:5353 and to the subnet broadcast address on port 4325,
/// which PeerScribe desktop and mobile nodes understand. On Android a Wi-Fi MulticastLock is
/// acquired while discovery runs, otherwise most devices drop inbound multicast.
///
/// Standalone Offline mDNS & Subnet Peer Discovery Service.
/// Discovers nearby PeerScribe nodes (phone-to-phone and phone-to-laptop) automatically
/// using RFC 6762 / RFC 6763 mDNS (224.0.0.251:5353) with subnet UDP broadcast fallback.
/// Operates entirely offline without internet, cloud, or central servers.
class MdnsDiscoveryService {
  static final MdnsDiscoveryService _instance = MdnsDiscoveryService._internal();
  factory MdnsDiscoveryService() => _instance;
  MdnsDiscoveryService._internal();

  static const String mdnsServiceType = '_peerscribe._tcp.local';
  static const int mdnsPort = 5353;
  static const int broadcastFallbackPort = 4325;
  static final InternetAddress mdnsMulticastAddress = InternetAddress('224.0.0.251');
  static const MethodChannel _netChannel = MethodChannel('com.peerscribe.mesh/net');

  RawDatagramSocket? _mdnsSocket;
  RawDatagramSocket? _broadcastSocket;

  bool _isRunning = false;
  Timer? _announceTimer;
  Timer? _pruneTimer;

  String _localNodeId = 'node_mobile_flutter';
  final String _localPlatform = 'android-flutter';
  String _localRole = 'MEDICAL_RESPONDER';
  int _localPort = 4322;
  List<String> _localIps = ['127.0.0.1'];

  final Map<String, DiscoveredPeer> _discoveredPeers = {};
  final StreamController<List<DiscoveredPeer>> _peersController =
      StreamController<List<DiscoveredPeer>>.broadcast();

  Stream<List<DiscoveredPeer>> get peersStream => _peersController.stream;
  List<DiscoveredPeer> get discoveredPeers => _discoveredPeers.values.toList();
  bool get isRunning => _isRunning;

  /// Starts the mDNS and UDP subnet broadcast discovery services.
  Future<void> startDiscovery({
    required String localNodeId,
    required int localPort,
    String? pairingPin, // ignored; kept for API compatibility. Never announced.
    String role = 'MEDICAL_RESPONDER',
    List<String>? localIps,
  }) async {
    if (_isRunning) return;
    _isRunning = true;

    _localNodeId = localNodeId;
    _localPort = localPort;
    _localRole = role;
    if (localIps != null && localIps.isNotEmpty) {
      _localIps = localIps;
    }

    try {
      await _netChannel.invokeMethod('acquireMulticastLock');
    } catch (_) {}

    try {
      // 1. Bind mDNS Multicast Socket (224.0.0.251:5353)
      try {
        _mdnsSocket = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4,
          mdnsPort,
          reuseAddress: true,
          reusePort: true,
        );
        _mdnsSocket?.broadcastEnabled = true;
        _mdnsSocket?.multicastLoopback = false;
        try {
          _mdnsSocket?.joinMulticast(mdnsMulticastAddress);
        } catch (_) {}

        _mdnsSocket?.listen((event) => _handleSocketEvent(_mdnsSocket, 'mDNS'));
      } catch (e) {
        // Port 5353 may be held by the OS responder; broadcast fallback still works.
      }

      // 2. Bind Subnet UDP Broadcast Fallback Socket (port 4325)
      try {
        _broadcastSocket = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4,
          broadcastFallbackPort,
          reuseAddress: true,
          reusePort: true,
        );
        _broadcastSocket?.broadcastEnabled = true;
        _broadcastSocket?.multicastLoopback = false;

        _broadcastSocket?.listen((event) => _handleSocketEvent(_broadcastSocket, 'UDP_BROADCAST'));
      } catch (e) {
        // Broadcast fallback unavailable on this network; multicast may still work.
      }

      // 3. Immediately send discovery query to find existing nodes
      await queryPeers();

      // 4. Send initial announcement
      await announcePresence();

      // 5. Periodic presence announcements every 5 seconds
      _announceTimer?.cancel();
      _announceTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        if (_isRunning) {
          announcePresence();
        }
      });

      // 6. Prune stale peers older than 45 seconds every 15 seconds
      _pruneTimer?.cancel();
      _pruneTimer = Timer.periodic(const Duration(seconds: 15), (_) {
        _pruneStalePeers();
      });

      
    } catch (err) {
      // Discovery is best-effort; sync to paired peers still works by address.
    }
  }

  void _handleSocketEvent(RawDatagramSocket? socket, String medium) {
    if (socket == null) return;
    final datagram = socket.receive();
    if (datagram == null) return;

    try {
      final rawStr = utf8.decode(datagram.data);
      final json = jsonDecode(rawStr) as Map<String, dynamic>;

      final type = json['type']?.toString();
      final senderNodeId = json['nodeId']?.toString();

      // Ignore loopback reflections of our own announcements
      if (senderNodeId == _localNodeId) return;

      if (type == 'PEERSCRIBE_MDNS_QUERY') {
        // Reply with our announcement
        _sendDatagramTo(socket, datagram.address, datagram.port, _buildAnnouncementPayload());
        return;
      }

      if (type == 'PEERSCRIBE_MDNS_ANNOUNCE' || type == 'PEERSCRIBE_DISCOVERY') {
        final sourceIp = datagram.address.address;
        final peer = DiscoveredPeer.fromJson(json, sourceIp, medium: medium);
        registerPeer(peer);
      }
    } catch (_) {
      // Ignore malformed or foreign packets on shared ports
    }
  }

  Map<String, dynamic> _buildAnnouncementPayload() {
    return {
      'type': 'PEERSCRIBE_MDNS_ANNOUNCE',
      'service': mdnsServiceType,
      'nodeId': _localNodeId,
      'platform': _localPlatform,
      'ip': _localIps.isNotEmpty ? _localIps.first : '127.0.0.1',
      'port': _localPort,
      'role': _localRole,
      'requiresPairing': true,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
    };
  }

  /// Announces device presence to both mDNS multicast and subnet broadcast.
  Future<void> announcePresence() async {
    final payload = _buildAnnouncementPayload();
    final data = utf8.encode(jsonEncode(payload));

    // Send to mDNS multicast
    if (_mdnsSocket != null) {
      try {
        _mdnsSocket?.send(data, mdnsMulticastAddress, mdnsPort);
      } catch (_) {}
    }

    // Send to subnet broadcast
    if (_broadcastSocket != null) {
      try {
        _broadcastSocket?.send(data, InternetAddress('255.255.255.255'), broadcastFallbackPort);
      } catch (_) {}
    }
  }

  /// Queries nearby devices by sending an mDNS/broadcast query.
  Future<void> queryPeers() async {
    final queryPayload = {
      'type': 'PEERSCRIBE_MDNS_QUERY',
      'service': mdnsServiceType,
      'nodeId': _localNodeId,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
    };
    final data = utf8.encode(jsonEncode(queryPayload));

    if (_mdnsSocket != null) {
      try {
        _mdnsSocket?.send(data, mdnsMulticastAddress, mdnsPort);
      } catch (_) {}
    }
    if (_broadcastSocket != null) {
      try {
        _broadcastSocket?.send(data, InternetAddress('255.255.255.255'), broadcastFallbackPort);
      } catch (_) {}
    }
  }

  void _sendDatagramTo(RawDatagramSocket socket, InternetAddress address, int port, Map<String, dynamic> payload) {
    try {
      final data = utf8.encode(jsonEncode(payload));
      socket.send(data, address, port);
    } catch (_) {}
  }

  void _pruneStalePeers() {
    final cutoff = DateTime.now().subtract(const Duration(seconds: 45));
    final initialCount = _discoveredPeers.length;
    _discoveredPeers.removeWhere((_, peer) => peer.lastSeen.isBefore(cutoff));
    if (_discoveredPeers.length != initialCount) {
      _peersController.add(discoveredPeers);
    }
  }

  /// Injects a peer (e.g. from BLE or manual IP probe).
  void registerPeer(DiscoveredPeer peer) {
    _discoveredPeers[peer.nodeId] = _merge(_discoveredPeers[peer.nodeId], peer);
    _peersController.add(discoveredPeers);
  }

  /// Keeps the best-known Wi-Fi address and Bluetooth address when a device is seen over
  /// several media.
  static DiscoveredPeer _merge(DiscoveredPeer? old, DiscoveredPeer n) {
    if (old == null) return n;
    return DiscoveredPeer(
      nodeId: n.nodeId,
      platform: n.platform,
      ipAddress: n.ipAddress.isNotEmpty ? n.ipAddress : old.ipAddress,
      port: n.ipAddress.isNotEmpty ? n.port : old.port,
      role: n.role,
      requiresPairing: n.requiresPairing,
      medium: (old.medium != n.medium && old.lastSeen.isAfter(DateTime.now().subtract(const Duration(seconds: 45))))
          ? 'BLE+WIFI'
          : n.medium,
      lastSeen: n.lastSeen,
      bleAddress: n.bleAddress ?? old.bleAddress,
      rssi: n.rssi ?? old.rssi,
    );
  }

  Future<void> stop() async {
    _isRunning = false;
    _announceTimer?.cancel();
    _pruneTimer?.cancel();

    try {
      _mdnsSocket?.close();
    } catch (_) {}
    try {
      _broadcastSocket?.close();
    } catch (_) {}

    _mdnsSocket = null;
    _broadcastSocket = null;
    try {
      await _netChannel.invokeMethod('releaseMulticastLock');
    } catch (_) {}
    _discoveredPeers.clear();
    _peersController.add([]);
  }
}
