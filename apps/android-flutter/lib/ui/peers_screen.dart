import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../core/identity/node_identity.dart';
import '../core/platform/permissions_service.dart';
import '../core/settings/app_settings.dart';
import '../core/sync/ble_mesh_service.dart';
import '../core/sync/lan_sync_service.dart';
import '../core/sync/mdns_discovery_service.dart';
import '../core/sync/network_controller.dart';
import 'theme.dart';
import 'widgets/format.dart';

/// Devices & Sync. No pairing codes: nearby PeerScribe phones connect automatically (while
/// auto-connect is on) over Wi-Fi/hotspot when possible, otherwise over Bluetooth.
class PeersScreen extends StatefulWidget {
  const PeersScreen({super.key});
  @override
  State<PeersScreen> createState() => _PeersScreenState();
}

class _PeersScreenState extends State<PeersScreen> {
  final _lan = LanSyncService();
  final _net = NetworkController();
  final List<StreamSubscription> _subs = [];
  Timer? _tick;
  List<Map<String, dynamic>> _peers = [];
  List<DiscoveredPeer> _nearby = [];
  CapabilityState? _btPerm;

  @override
  void initState() {
    super.initState();
    _subs.add(_lan.peersChanged.listen((_) => _reload()));
    _subs.add(MdnsDiscoveryService().peersStream.listen((p) {
      if (mounted) setState(() => _nearby = p);
    }));
    _subs.add(_net.statusStream.listen((_) {
      if (mounted) setState(() {});
    }));
    _subs.add(_net.syncResults.listen((_) => _reload()));
    _nearby = MdnsDiscoveryService().discoveredPeers;
    _tick = Timer.periodic(const Duration(seconds: 5), (_) {
      if (mounted) setState(() {});
    });
    _reload();
    _checkPermission();
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    _tick?.cancel();
    super.dispose();
  }

  Future<void> _checkPermission() async {
    final s = await PermissionsService().status(AppCapability.nearbyDevices);
    if (mounted) setState(() => _btPerm = s);
  }

  Future<void> _reload() async {
    final p = await _lan.getAllPeers();
    if (mounted) setState(() => _peers = p);
  }

  void _snack(String m, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(m), backgroundColor: error ? TacticalTheme.triageRed : null));
  }

  Future<void> _enableBluetooth() async {
    final s = await PermissionsService().request(AppCapability.nearbyDevices);
    await PermissionsService().request(AppCapability.notifications);
    if (s == CapabilityState.permanentlyDenied) {
      _snack('Nearby-devices permission is blocked. Enable it in system Settings.', error: true);
      await PermissionsService().openSettings();
    } else if (s != CapabilityState.granted) {
      _snack('Bluetooth needs the Nearby devices permission.', error: true);
    }
    await _net.stop();
    await _net.applyMode();
    await _checkPermission();
  }

  Future<bool> _confirm(String title, String body) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('CANCEL')),
          ElevatedButton(onPressed: () => Navigator.pop(c, true), child: const Text('CONFIRM')),
        ],
      ),
    );
    return ok == true;
  }

  Map<String, dynamic>? _peerRow(String nodeId) {
    for (final p in _peers) {
      if (p['node_id'] == nodeId) return p;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final id = NodeIdentity();
    final dormant = AppSettings().mode == DutyMode.dormant;
    final auto = AppSettings().autoConnect;
    final scan = BleMeshService().lastScanStatus;
    final ips = _net.localIps;

    // Union of devices seen nearby and devices known from before.
    final ids = <String>{..._nearby.map((n) => n.nodeId), ..._peers.map((p) => p['node_id'] as String)};
    ids.remove(_lan.nodeId);
    final rows = ids.toList()
      ..sort((a, b) {
        final na = _nearby.any((n) => n.nodeId == a) || _net.isNearby(a) ? 0 : 1;
        final nb = _nearby.any((n) => n.nodeId == b) || _net.isNearby(b) ? 0 : 1;
        return na != nb ? na.compareTo(nb) : a.compareTo(b);
      });

    return Scaffold(
      appBar: AppBar(title: const Text('DEVICES & SYNC')),
      body: RefreshIndicator(
        onRefresh: () async {
          await _net.tick();
          await _reload();
        },
        child: ListView(padding: const EdgeInsets.all(16), children: [
          if (dormant)
            const Card(
              color: TacticalTheme.surfaceVariant,
              child: ListTile(
                leading: Icon(Icons.portable_wifi_off),
                title: Text('DORMANT mode: all radios are off'),
                subtitle: Text('Switch to FIELD or EMERGENCY on the home screen to sync.'),
              ),
            ),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('THIS PHONE', style: TextStyle(color: TacticalTheme.textSecondary, fontSize: 11, fontWeight: FontWeight.bold)),
                const SizedBox(height: 6),
                Text(id.isInitialized ? 'ID ${shortNodeId(id.nodeId)} • ${id.fingerprint}' : '—',
                    style: const TextStyle(fontSize: 12)),
                const SizedBox(height: 4),
                _statusLine(
                  Icons.wifi,
                  ips.isEmpty ? 'No Wi-Fi/hotspot address — Bluetooth will be used' : 'Wi-Fi ${ips.first}:${_lan.port}',
                  ips.isEmpty ? TacticalTheme.textMuted : TacticalTheme.triageGreen,
                ),
                _statusLine(
                    Icons.bluetooth,
                    Platform.isAndroid ? 'Bluetooth: ${_bleLabel(scan, _btPerm)}' : 'Bluetooth: phone only — this laptop syncs over Wi-Fi',
                    scan == BleStartStatus.started
                        ? TacticalTheme.triageGreen
                        : (Platform.isAndroid ? TacticalTheme.triageRed : TacticalTheme.textMuted)),
                if (Platform.isAndroid && scan != BleStartStatus.started)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: OutlinedButton.icon(
                      key: const Key('enable_bluetooth'),
                      onPressed: dormant ? null : _enableBluetooth,
                      icon: const Icon(Icons.bluetooth_searching),
                      label: const Text('ENABLE BLUETOOTH'),
                    ),
                  ),
                const Divider(),
                SwitchListTile(
                  key: const Key('auto_connect'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Auto-connect to nearby PeerScribe phones'),
                  subtitle: Text(
                    auto
                        ? 'On: any nearby phone running PeerScribe connects and receives casualty records automatically. Block a device to stop it.'
                        : 'Off: only devices you allow below can connect.',
                    style: const TextStyle(fontSize: 11),
                  ),
                  value: auto,
                  onChanged: (v) async {
                    await AppSettings().setAutoConnect(v);
                    setState(() {});
                  },
                ),
              ]),
            ),
          ),
          const SizedBox(height: 12),
          const Text('DEVICES', style: TextStyle(color: TacticalTheme.textSecondary, fontWeight: FontWeight.bold)),
          if (rows.isEmpty)
            const Padding(
              padding: EdgeInsets.all(12),
              child: Text(
                'No PeerScribe phones found yet. Keep both phones within ~10 m with Bluetooth on and PeerScribe open in FIELD mode.',
                style: TextStyle(color: TacticalTheme.textMuted),
              ),
            ),
          ...rows.map(_deviceTile),
          const SizedBox(height: 16),
          const Text('SYNC LOG', style: TextStyle(color: TacticalTheme.textSecondary, fontWeight: FontWeight.bold)),
          if (_net.syncLog.isEmpty)
            const Padding(
              padding: EdgeInsets.all(12),
              child: Text('No sync attempts yet.', style: TextStyle(color: TacticalTheme.textMuted)),
            ),
          ..._net.syncLog.take(20).map(_logTile),
          if (_net.bleLink != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                'Bluetooth link: ${_net.bleLink!.framesSent} frames / ${(_net.bleLink!.bytesSent / 1024).toStringAsFixed(1)} KB sent, '
                '${_net.bleLink!.framesReceived} frames / ${(_net.bleLink!.bytesReceived / 1024).toStringAsFixed(1)} KB received',
                key: const Key('ble_counters'),
                style: const TextStyle(color: TacticalTheme.textMuted, fontSize: 11),
              ),
            ),
          if (_net.status.lastEvent != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text('Last event: ${_net.status.lastEvent}', style: const TextStyle(color: TacticalTheme.textMuted, fontSize: 11)),
            ),
        ]),
      ),
    );
  }

  Widget _statusLine(IconData icon, String text, Color color) => Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Row(children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 6),
          Expanded(child: Text(text, style: const TextStyle(fontSize: 12))),
        ]),
      );

  Widget _deviceTile(String nodeId) {
    final near = _nearby.where((n) => n.nodeId == nodeId).firstOrNull;
    final row = _peerRow(nodeId);
    final blocked = (row?['revoked'] as int? ?? 0) != 0;
    final known = row != null && (row['pairing_status'] == 'PAIRED' || row['pairing_status'] == 'ALLOWED');
    final syncing = _net.isSyncing(nodeId);
    final auto = AppSettings().autoConnect;
    final viaWifi = near != null && near.ipAddress.isNotEmpty && _net.localIps.any((ip) => sameSubnet24(ip, near.ipAddress));
    final inRange = near != null || _net.isNearby(nodeId);
    final viaBle = inRange && near?.bleAddress != null;
    final lastSync = row?['last_sync_utc'] as String?;

    String status;
    Color color;
    if (blocked) {
      status = 'Blocked';
      color = TacticalTheme.triageRed;
    } else if (syncing) {
      status = 'Syncing…';
      color = TacticalTheme.primary;
    } else if (!inRange) {
      status = lastSync == null
          ? 'Not nearby'
          : 'Not nearby • synced ${formatAge(DateTime.now().toUtc().difference(DateTime.parse(lastSync).toUtc()))}';
      color = TacticalTheme.textMuted;
    } else if (lastSync != null) {
      status = 'Synced ${formatAge(DateTime.now().toUtc().difference(DateTime.parse(lastSync).toUtc()))}';
      color = TacticalTheme.triageGreen;
    } else if (known || auto) {
      status = 'Connecting…';
      color = TacticalTheme.triageYellow;
    } else {
      status = 'Not allowed (auto-connect off)';
      color = TacticalTheme.textMuted;
    }

    final routes = [
      if (viaWifi) 'Wi-Fi',
      if (viaBle) 'Bluetooth',
    ];
    return Card(
      key: Key('device_$nodeId'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(inRange ? Icons.phone_android : Icons.phonelink_off, color: color),
            const SizedBox(width: 8),
            Expanded(child: Text(shortNodeId(nodeId), style: const TextStyle(fontWeight: FontWeight.bold))),
            Text(status, style: TextStyle(color: color, fontSize: 12)),
          ]),
          Text(
            [
              if (near != null) 'In range${near.rssi != null ? ' (${near.rssi} dBm)' : ''}',
              if (routes.isNotEmpty) 'via ${routes.join(' / ')}',
              if (inRange && (row?['retry_count'] as int? ?? 0) > 0) 'retrying',
              if (!inRange) 'will sync automatically when it is nearby again',
            ].join(' • '),
            style: const TextStyle(color: TacticalTheme.textMuted, fontSize: 11),
          ),
          Wrap(spacing: 4, children: [
            if (!blocked && (known || auto))
              TextButton(
                onPressed: syncing || AppSettings().mode == DutyMode.dormant ? null : () => _net.syncNow(nodeId),
                child: const Text('SYNC NOW'),
              ),
            if (!blocked && !known && !auto && near != null)
              TextButton(onPressed: () => _net.allowAndConnect(nodeId), child: const Text('ALLOW & CONNECT')),
            if (!blocked)
              TextButton(
                onPressed: () async {
                  if (await _confirm('Block ${shortNodeId(nodeId)}?',
                      'This phone stops sending records to it and refuses its connections. Records already received are kept.')) {
                    await _lan.blockPeer(nodeId);
                  }
                },
                child: const Text('BLOCK', style: TextStyle(color: TacticalTheme.triageRed)),
              )
            else
              TextButton(onPressed: () => _lan.unblockPeer(nodeId), child: const Text('UNBLOCK')),
          ]),
        ]),
      ),
    );
  }

  Widget _logTile(SyncLogEntry e) => ListTile(
        dense: true,
        contentPadding: EdgeInsets.zero,
        leading: Icon(
          e.transport == 'BLUETOOTH' ? Icons.bluetooth : (e.transport == 'WIFI' ? Icons.wifi : Icons.help_outline),
          color: e.success ? TacticalTheme.triageGreen : TacticalTheme.triageRed,
          size: 18,
        ),
        title: Text(
          '${shortNodeId(e.peerNodeId)}: ${e.success ? '${e.sent} sent, ${e.received} received${e.rejected > 0 ? ', ${e.rejected} rejected' : ''}' : 'failed'}',
          style: const TextStyle(fontSize: 12),
        ),
        subtitle: Text(
          '${formatClock(e.time)}${e.success ? '' : ' • ${e.message ?? ''}'}',
          style: const TextStyle(fontSize: 11),
        ),
      );

  static String _bleLabel(BleStartStatus? s, CapabilityState? perm) {
    if (perm != null && perm != CapabilityState.granted && perm != CapabilityState.unavailable) return 'permission needed';
    return switch (s) {
      BleStartStatus.started => 'on, scanning and advertising',
      BleStartStatus.bluetoothOff => 'turned off on this phone',
      BleStartStatus.permissionDenied => 'permission needed',
      BleStartStatus.unsupported => 'not supported on this phone',
      BleStartStatus.unavailable => 'unavailable',
      null => 'not started',
    };
  }
}
