import 'dart:async';
import 'dart:math';

import 'package:flutter/services.dart';

import '../gateway/internet_gateway.dart';
import '../identity/node_identity.dart';
import '../settings/app_settings.dart';
import '../storage/database_helper.dart';
import 'ble_link.dart';
import 'ble_mesh_service.dart';
import 'lan_sync_service.dart';
import 'mdns_discovery_service.dart';

/// Snapshot of networking state for the UI.
class NetworkStatus {
  final bool running;
  final bool dormant;
  final List<String> localIps;
  final BleStartStatus? bleAdvertise;
  final BleStartStatus? bleScan;
  final String? lastEvent;
  const NetworkStatus({
    required this.running,
    required this.dormant,
    required this.localIps,
    this.bleAdvertise,
    this.bleScan,
    this.lastEvent,
  });
}

/// One sync attempt, for the on-screen sync log.
class SyncLogEntry {
  final DateTime time;
  final String peerNodeId;
  final String transport;
  final bool success;
  final int sent;
  final int received;
  final int rejected;
  final String? message;
  SyncLogEntry(this.time, this.peerNodeId, this.transport, this.success, this.sent, this.received, this.rejected, this.message);
}

class _Sighting {
  List<String> ips;
  int port;
  String? ble;
  DateTime lastSeen;
  final DateTime firstSeen;
  _Sighting(this.ips, this.port, this.ble, this.lastSeen) : firstSeen = lastSeen;
}

bool sameSubnet24(String a, String b) {
  final pa = a.split('.'), pb = b.split('.');
  return pa.length == 4 && pb.length == 4 && pa[0] == pb[0] && pa[1] == pb[1] && pa[2] == pb[2];
}

/// Owns every radio/network component and the automatic sync loop.
///
/// * FIELD / EMERGENCY: HTTP server, UDP discovery, BLE beacon + scan + GATT data link, the sync
///   scheduler and the Android foreground service run.
/// * DORMANT: everything is stopped and sessions are dropped.
/// * Devices are connected automatically (no codes) while auto-connect is on; blocked devices
///   never. Transport per attempt: Wi-Fi/hotspot when reachable, otherwise Bluetooth.
class NetworkController {
  static final NetworkController _instance = NetworkController._internal();
  factory NetworkController() => _instance;
  NetworkController._internal();

  static const MethodChannel _serviceChannel = MethodChannel('com.peerscribe.mesh/service');
  /// Auto sync: every 15 s with all nearby PeerScribe phones. On top of this, a new record
  /// (created here or received) and a device coming into range trigger a sync at once.
  static const Duration tickInterval = Duration(seconds: 15);
  /// Delay that groups several new records (e.g. a casualty and its triage) into one sync.
  static const Duration pushDebounce = Duration(milliseconds: 1500);
  static const Duration baseBackoff = Duration(seconds: 15);
  static const Duration maxBackoff = Duration(minutes: 2);
  /// Below the tick interval so each 30 s pass syncs every nearby phone.
  static const Duration idlePullInterval = Duration(seconds: 12);
  /// How long the higher-id phone waits for the lower-id phone to dial first.
  Duration tieBreakWait = const Duration(seconds: 8);
  /// A device counts as nearby while its beacon/announcement was heard this recently. Only
  /// nearby devices are dialled: Android rotates Bluetooth addresses, so an old address just
  /// times out and blocks the radio for the phone that really is next to us.
  static const Duration nearbyWindow = Duration(seconds: 90);
  /// Over Bluetooth only one phone of a pair dials (smaller node id). The other dials only if
  /// the pair has not synced for this long (e.g. it cannot hear the other phone's beacon).
  static const Duration bleYieldWindow = Duration(seconds: 75);

  final LanSyncService _lan = LanSyncService();
  final DatabaseHelper _db = DatabaseHelper();
  final _random = Random();

  /// Overridable for tests.
  BleLink Function() bleLinkFactory = () => BleLink(MethodChannelBleLinkPlatform());
  BleLink? _ble;
  BleLink? get bleLink => _ble;

  bool _running = false;
  bool _ticking = false;
  Timer? _timer;
  final List<StreamSubscription> _subs = [];
  List<String> _localIps = const [];
  String? _lastEvent;
  final Set<String> _inFlight = {};
  final Map<String, _Sighting> _sightings = {};
  final List<SyncLogEntry> _log = [];

  final _statusController = StreamController<NetworkStatus>.broadcast();
  Stream<NetworkStatus> get statusStream => _statusController.stream;
  final _syncCompleted = StreamController<LanSyncResult>.broadcast();
  Stream<LanSyncResult> get syncResults => _syncCompleted.stream;

  bool _bleBusy = false;
  Timer? _pushTimer;
  DateTime _lastLocalChange = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  bool get isRunning => _running;
  List<String> get localIps => _localIps;
  List<SyncLogEntry> get syncLog => List.unmodifiable(_log.reversed);
  bool isSyncing(String nodeId) => _inFlight.contains(nodeId);

  /// True while [nodeId]'s beacon or Wi-Fi announcement was heard within [nearbyWindow].
  bool isNearby(String nodeId) {
    final s = _sightings[nodeId];
    return s != null && DateTime.now().difference(s.lastSeen) <= nearbyWindow;
  }

  /// When this phone last heard [nodeId] (this session), or null.
  DateTime? lastHeard(String nodeId) => _sightings[nodeId]?.lastSeen;

  /// Tests: pretend [nodeId] was last heard [age] ago.
  void ageSightingForTest(String nodeId, Duration age) {
    final s = _sightings[nodeId];
    if (s != null) s.lastSeen = DateTime.now().subtract(age);
  }

  NetworkStatus get status => NetworkStatus(
        running: _running,
        dormant: AppSettings().mode == DutyMode.dormant,
        localIps: _localIps,
        bleAdvertise: BleMeshService().lastAdvertiseStatus,
        bleScan: BleMeshService().lastScanStatus,
        lastEvent: _lastEvent,
      );

  void _emit([String? event]) {
    if (event != null) _lastEvent = event;
    _statusController.add(status);
  }

  Future<void> applyMode() async {
    if (AppSettings().mode == DutyMode.dormant) {
      await stop();
    } else {
      await start();
    }
    await InternetGateway().apply(); // internet gateway follows the duty mode and its setting
  }

  Future<void> start() async {
    if (_running) {
      await _refreshDiscovery();
      return;
    }
    if (!NodeIdentity().isInitialized) return;
    _running = true;
    await _lan.startServer(port: _lan.port);
    _ble ??= bleLinkFactory();
    _lan.attachBleLink(_ble!);
    await _refreshDiscovery(force: true);

    _subs.add(BleMeshService().sightings.listen((p) => onPeerSeen(p.nodeId, p.ipAddresses, p.port, p.bleAddress, 'BLE')));
    _subs.add(MdnsDiscoveryService().peersStream.listen((peers) {
      for (final p in peers) {
        if (p.medium == 'BLE') continue;
        onPeerSeen(p.nodeId, p.ipAddress.isEmpty ? const [] : [p.ipAddress], p.port, null, p.medium);
      }
    }));
    _subs.add(BleMeshService().adapterState.listen((s) {
      if (s == 'ON' && _running) _refreshDiscovery(force: true);
      _emit('Bluetooth $s');
    }));
    // A new record (created here, or received and to be passed on) is sent to nearby phones
    // straight away instead of waiting for the next tick.
    _subs.add(_db.inserted.listen((_) {
      _lastLocalChange = DateTime.now().toUtc();
      _pushTimer?.cancel();
      _pushTimer = Timer(pushDebounce, pushNow);
    }));
    _subs.add(_lan.incomingConnections.listen((e) {
      _emit('${e['transport'] == 'BLUETOOTH' ? 'Bluetooth' : 'Wi-Fi'} connection from ${_short(e['peerNodeId'])}');
    }));

    try {
      await _serviceChannel.invokeMethod('startForeground');
    } catch (_) {}

    _timer = Timer.periodic(tickInterval, (_) => tick());
    _emit('Networking started');
  }

  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    _pushTimer?.cancel();
    _pushTimer = null;
    for (final t in _pushRetry.values) {
      t.cancel();
    }
    _pushRetry.clear();
    _repush.clear();
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    _sightings.clear();
    await BleMeshService().stop();
    await MdnsDiscoveryService().stop();
    await _lan.stopServer();
    _lan.dropAllSessions();
    try {
      await _serviceChannel.invokeMethod('stopForeground');
    } catch (_) {}
    await InternetGateway().stop();
    final wasRunning = _running;
    _running = false;
    if (wasRunning) _emit('All radios stopped (DORMANT)');
  }

  Future<void> _refreshDiscovery({bool force = false}) async {
    final ips = await _lan.getLocalIpAddresses();
    final changed = ips.join(',') != _localIps.join(',');
    _localIps = ips;
    if (changed || force) {
      await MdnsDiscoveryService().stop();
      await MdnsDiscoveryService().startDiscovery(localNodeId: _lan.nodeId, localPort: _lan.port, localIps: ips);
      await BleMeshService().stop();
      await BleMeshService().startAdvertising(localNodeId: _lan.nodeId, port: _lan.port, ipAddresses: ips);
      await BleMeshService().startScanning();
      _emit(changed ? (ips.isEmpty ? 'No Wi-Fi/hotspot: using Bluetooth' : 'Wi-Fi address ${ips.first}') : null);
    }
  }

  /// A PeerScribe device was seen (Bluetooth beacon or Wi-Fi announcement). Public for tests.
  Future<void> onPeerSeen(String nodeId, List<String> ips, int port, String? bleAddress, String medium) async {
    if (!_running || nodeId == _lan.nodeId) return;
    try {
      await _onPeerSeen(nodeId, ips, port, bleAddress, medium);
    } catch (_) {
      // Discovery must never crash the app (e.g. a sighting arriving while the database is
      // closed for an emergency wipe); the next sighting is handled normally.
    }
  }

  Future<void> _onPeerSeen(String nodeId, List<String> ips, int port, String? bleAddress, String medium) async {
    final now = DateTime.now();
    final s = _sightings[nodeId];
    final cleanIps = ips.where((ip) => ip.isNotEmpty && ip != '127.0.0.1').toList();
    final cameBack = s == null || now.difference(s.lastSeen) > nearbyWindow;
    if (s == null) {
      _sightings[nodeId] = _Sighting(cleanIps, port, bleAddress, now);
    } else {
      if (cleanIps.isNotEmpty) {
        s.ips = cleanIps;
        s.port = port;
      }
      s.ble = bleAddress ?? s.ble;
      s.lastSeen = now;
    }
    final peer = await _db.getPeer(nodeId);
    final known = peer != null && peer['node_id'] == nodeId;
    if (known && (peer['revoked'] as int? ?? 0) != 0) return; // blocked
    if (known) {
      await _db.updatePeerFields(nodeId, {
        // A device that comes back into range is tried straight away; failures from while it
        // was away say nothing about the link now.
        if (cameBack) 'retry_count': 0,
        if (cameBack) 'next_retry_utc': null,
        'last_seen_utc': now.toUtc().toIso8601String(),
        if (bleAddress != null) 'ble_address': bleAddress,
        if (cleanIps.isNotEmpty) 'address': cleanIps.first,
        if (cleanIps.isNotEmpty) 'port': port,
      });
    }
    if (!_running) return;
    // A device that just came into range syncs at once (new device connected). Over Bluetooth
    // only one phone of the pair dials, so the yield rule still applies.
    await _maybeSync(nodeId, reason: cameBack ? 'came into range via $medium' : 'seen via $medium', arrived: cameBack);
  }

  /// Sends new records to every nearby phone now. Skips phones that already synced after the
  /// newest local change (they have it). Public for tests.
  Future<void> pushNow() async {
    try {
      for (final id in _sightings.keys.where(isNearby).toList()) {
        if (!_running) return;
        final peer = await _db.getPeer(id);
        final last = DateTime.tryParse(peer?['last_sync_utc']?.toString() ?? '');
        if (last != null && last.toUtc().isAfter(_lastLocalChange)) continue;
        await _maybeSync(id, reason: 'new record', push: true);
      }
    } catch (_) {
      // Stopped mid-way (DORMANT / wipe): the next tick or record tries again.
    }
  }

  Future<void> tick() async {
    if (!_running || _ticking) return;
    _ticking = true;
    try {
      await _refreshDiscovery();
      // Only devices that are actually nearby; devices last seen days ago are not dialled.
      for (final id in _sightings.keys.where(isNearby).toList()) {
        if (!_running) break;
        await _maybeSync(id, reason: 'scheduled');
      }
    } catch (_) {
      // Stopped mid-way (DORMANT / wipe); the next tick starts clean.
    } finally {
      _ticking = false;
    }
  }

  Duration backoffFor(int failures) {
    final ms = baseBackoff.inMilliseconds * pow(2, min(failures, 10)).toInt();
    final capped = min(ms, maxBackoff.inMilliseconds);
    return Duration(milliseconds: capped ~/ 2 + _random.nextInt(capped ~/ 2 + 1));
  }

  /// Ordered candidate transports for a peer: Wi-Fi (if on our local network and answering),
  /// then Bluetooth.
  Future<List<PeerTransport>> transportsFor(String nodeId, {bool probeWifi = true}) async {
    final out = <PeerTransport>[];
    final s = _sightings[nodeId];
    final peer = await _db.getPeer(nodeId);
    final ips = <String>{...?s?.ips, if (peer != null && (peer['address'] as String? ?? '').isNotEmpty) peer['address'] as String};
    final port = s?.port ?? (peer?['port'] as int?) ?? defaultTacticalMobilePort;
    if (_localIps.isNotEmpty) {
      for (final ip in ips) {
        if (!_localIps.any((mine) => sameSubnet24(mine, ip))) continue;
        if (!probeWifi || await _lan.isReachable('$ip:$port')) {
          out.add(HttpPeerTransport('$ip:$port'));
          break;
        }
      }
    }
    // Bluetooth only with the address from a recent beacon: Android rotates BLE addresses, so a
    // stored one from an earlier day points at nobody.
    final ble = isNearby(nodeId) ? s?.ble : null;
    if (ble != null && _ble != null) out.add(BlePeerTransport(_ble!, ble));
    return out;
  }

  /// [force]: manual "Sync now". [push]: new data or a device just arrived — skips the idle and
  /// back-off waits and the Bluetooth yield, but still honours blocking and auto-connect.
  Future<void> _maybeSync(String nodeId,
      {required String reason, bool force = false, bool push = false, bool arrived = false}) async {
    if (_inFlight.contains(nodeId)) {
      if (push) _repush.add(nodeId); // run again right after the current sync with this phone
      return;
    }
    final peer = await _db.getPeer(nodeId);
    final known = peer != null && peer['node_id'] == nodeId;
    if (known && (peer['revoked'] as int? ?? 0) != 0) return;
    final authorized = known && (peer['pairing_status'] == 'PAIRED' || peer['pairing_status'] == 'ALLOWED');
    if (!authorized && !AppSettings().autoConnect && !force) return;

    if (!force) {
      if (!isNearby(nodeId)) return; // out of range: nothing to try, nothing to count as failed
      if (known && !push && !arrived) {
        final next = DateTime.tryParse(peer['next_retry_utc']?.toString() ?? '');
        if (next != null && DateTime.now().toUtc().isBefore(next)) return;
        final last = DateTime.tryParse(peer['last_sync_utc']?.toString() ?? '');
        final outbox = await _db.getOutboxCount();
        if (outbox == 0 && last != null && DateTime.now().toUtc().difference(last) < idlePullInterval) return;
      } else if (!known) {
        // First contact: only one side dials, to avoid two simultaneous handshakes.
        final s = _sightings[nodeId];
        final iGoFirst = _lan.nodeId.compareTo(nodeId) < 0;
        if (!iGoFirst && s != null && DateTime.now().difference(s.firstSeen) < tieBreakWait) return;
      }
    }

    _inFlight.add(nodeId);
    _emit();
    try {
      var transports = await transportsFor(nodeId);
      if (transports.isEmpty) {
        if (force) _record(nodeId, 'NONE', false, 0, 0, 0, 'Not nearby: turn on Bluetooth or join the same Wi-Fi');
        return;
      }
      if (!force && !push && transports.every((t) => t is BlePeerTransport) && _shouldYieldBle(nodeId, peer)) {
        return; // the other phone dials this pair over Bluetooth
      }
      // One Bluetooth connection at a time: parallel GATT connects make Android time them out.
      if (_bleBusy) transports = transports.where((t) => t is! BlePeerTransport).toList();
      if (transports.isEmpty) {
        if (push) _retryPushSoon(nodeId); // Bluetooth busy with another phone: try again shortly
        return;
      }
      LanSyncResult? last;
      for (final t in transports) {
        final isBle = t is BlePeerTransport;
        if (isBle) {
          if (_bleBusy) break;
          _bleBusy = true;
        }
        try {
          last = await _lan.syncVia(t, expectedPeerNodeId: nodeId);
        } finally {
          if (isBle) _bleBusy = false;
        }
        if (last.success) break;
      }
      if (last == null) return;
      final r = last;
      _record(nodeId, r.transport, r.success, r.eventsSent, r.eventsReceived, r.eventsRejected, r.errorMessage);
      if (r.success) {
        _emit('Synced with ${_short(nodeId)} over ${r.transport == 'BLUETOOTH' ? 'Bluetooth' : 'Wi-Fi'}: '
            '${r.eventsSent} sent, ${r.eventsReceived} received');
      } else {
        await _fail(nodeId, true);
        _emit('Sync with ${_short(nodeId)} failed ($reason): ${r.errorMessage}');
      }
      _syncCompleted.add(r);
    } finally {
      _inFlight.remove(nodeId);
      _emit();
      if (_repush.remove(nodeId)) scheduleMicrotask(() => _maybeSync(nodeId, reason: 'new record', push: true));
    }
  }

  final Set<String> _repush = {};
  final Map<String, Timer> _pushRetry = {};

  void _retryPushSoon(String nodeId) {
    if (_pushRetry.containsKey(nodeId)) return;
    _pushRetry[nodeId] = Timer(const Duration(seconds: 3), () {
      _pushRetry.remove(nodeId);
      if (_running) _maybeSync(nodeId, reason: 'new record', push: true);
    });
  }

  /// Over Bluetooth the phone with the larger node id lets the other one dial, unless the pair
  /// has not synced for [bleYieldWindow] (the other phone may not hear our beacon).
  bool _shouldYieldBle(String nodeId, Map<String, dynamic>? peer) {
    if (_lan.nodeId.compareTo(nodeId) < 0) return false; // we are the dialler
    final last = DateTime.tryParse(peer?['last_sync_utc']?.toString() ?? '');
    final s = _sightings[nodeId];
    final since = last ?? s?.firstSeen.toUtc();
    if (since == null) return false;
    return DateTime.now().toUtc().difference(since.toUtc()) < bleYieldWindow;
  }

  Future<void> _fail(String nodeId, bool known) async {
    final peer = await _db.getPeer(nodeId);
    if (peer == null || peer['node_id'] != nodeId) return;
    final failures = (peer['retry_count'] as int? ?? 0) + 1;
    await _db.updatePeerFields(nodeId, {
      'retry_count': failures,
      'next_retry_utc': DateTime.now().toUtc().add(backoffFor(failures)).toIso8601String(),
    });
  }

  void _record(String nodeId, String transport, bool ok, int sent, int received, int rejected, String? msg) {
    _log.add(SyncLogEntry(DateTime.now(), nodeId, transport, ok, sent, received, rejected, msg));
    if (_log.length > 50) _log.removeAt(0);
  }

  /// Manual "Sync now" from the UI (ignores backoff and tie-break).
  Future<void> syncNow(String nodeId) => _maybeSync(nodeId, reason: 'manual', force: true);

  /// With auto-connect off: allow a nearby device and connect to it now.
  Future<void> allowAndConnect(String nodeId) async {
    final s = _sightings[nodeId];
    await _lan.allowPeer(nodeId, address: s?.ips.isNotEmpty == true ? s!.ips.first : null, port: s?.port, bleAddress: s?.ble);
    await _maybeSync(nodeId, reason: 'allowed', force: true);
  }

  static String _short(String? id) => id == null ? '?' : (id.length > 13 ? id.substring(0, 13) : id);
}
