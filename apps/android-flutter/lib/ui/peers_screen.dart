import 'dart:async';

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

/// Devices & Sync: identity, pairing, discovered devices, authorized peers (PS-012, PS-025).
class PeersScreen extends StatefulWidget {
  const PeersScreen({super.key});
  @override
  State<PeersScreen> createState() => _PeersScreenState();
}

class _PeersScreenState extends State<PeersScreen> {
  final _lan = LanSyncService();
  final List<StreamSubscription> _subs = [];
  Timer? _tick;
  List<Map<String, dynamic>> _peers = [];
  List<DiscoveredPeer> _discovered = [];
  String? _busyPeer;

  @override
  void initState() {
    super.initState();
    _subs.add(_lan.peersChanged.listen((_) => _reload()));
    _subs.add(MdnsDiscoveryService().peersStream.listen((p) => setState(() => _discovered = p)));
    _subs.add(NetworkController().statusStream.listen((_) => setState(() {})));
    _subs.add(_lan.incomingPairings.listen(_onIncomingPairing));
    _discovered = MdnsDiscoveryService().discoveredPeers;
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _lan.isPinActive()) setState(() {});
    });
    _reload();
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    _tick?.cancel();
    super.dispose();
  }

  Future<void> _onIncomingPairing(Map<String, String> e) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Device paired with this phone'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(e['sas'] ?? '', key: const Key('host_sas_code'),
              style: const TextStyle(fontSize: 32, fontWeight: FontWeight.bold, letterSpacing: 4)),
          const SizedBox(height: 8),
          Text('${shortNodeId(e['peerNodeId'])} paired using your code. Check that its screen shows the same verification code.'),
        ]),
        actions: [
          TextButton(
            onPressed: () async {
              Navigator.pop(c);
              await _lan.revokePeer(e['peerNodeId']!);
              _snack('Device revoked.');
            },
            child: const Text('CODES DIFFER — REVOKE'),
          ),
          ElevatedButton(onPressed: () => Navigator.pop(c), child: const Text('MATCH')),
        ],
      ),
    );
    await _reload();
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
      _snack('Bluetooth discovery needs the Nearby devices permission.', error: true);
    }
    await NetworkController().stop();
    await NetworkController().applyMode();
    if (mounted) setState(() {});
  }

  Future<void> _pairDialog({String? host}) async {
    final hostCtl = TextEditingController(text: host ?? '');
    final codeCtl = TextEditingController();
    final res = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (c) {
        String? error;
        bool busy = false;
        return StatefulBuilder(builder: (c, set) {
          return AlertDialog(
            backgroundColor: TacticalTheme.surface,
            title: const Text('PAIR WITH DEVICE'),
            content: Column(mainAxisSize: MainAxisSize.min, children: [
              const Text('On the other device open Devices & Sync → Generate pairing code, then enter its address and code.',
                  style: TextStyle(color: TacticalTheme.textSecondary, fontSize: 12)),
              TextField(
                key: const Key('pair_host'),
                controller: hostCtl,
                decoration: const InputDecoration(labelText: 'Address (IP:port)', hintText: '192.168.43.20:4322'),
              ),
              TextField(
                key: const Key('pair_code'),
                controller: codeCtl,
                textCapitalization: TextCapitalization.characters,
                decoration: const InputDecoration(labelText: 'Pairing code', hintText: 'XXXX-XXXX'),
              ),
              if (busy) const Padding(padding: EdgeInsets.only(top: 12), child: CircularProgressIndicator()),
              if (error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(error!, style: const TextStyle(color: TacticalTheme.triageRed, fontSize: 12)),
                ),
            ]),
            actions: [
              TextButton(onPressed: busy ? null : () => Navigator.pop(c), child: const Text('CANCEL')),
              ElevatedButton(
                key: const Key('pair_submit'),
                onPressed: busy
                    ? null
                    : () async {
                        if (hostCtl.text.trim().isEmpty || codeCtl.text.trim().isEmpty) {
                          set(() => error = 'Address and pairing code are both required.');
                          return;
                        }
                        set(() {
                          busy = true;
                          error = null;
                        });
                        try {
                          final creds = await _lan.pairWithPeer(hostCtl.text.trim(), codeCtl.text.trim().toUpperCase());
                          if (c.mounted) Navigator.pop(c, creds);
                        } catch (e) {
                          set(() {
                            busy = false;
                            error = e.toString().contains('401')
                                ? 'Code rejected or expired. Generate a new code on the other device.'
                                : e.toString().contains('429')
                                    ? 'Too many failed attempts. Wait 5 minutes.'
                                    : 'Could not reach the device. Check you are on the same Wi-Fi or hotspot.';
                          });
                        }
                      },
                child: const Text('PAIR'),
              ),
            ],
          );
        });
      },
    );
    hostCtl.dispose();
    codeCtl.dispose();
    if (res == null || !mounted) return;
    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Confirm the code on both screens'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text('${res['sas']}', key: const Key('sas_code'), style: const TextStyle(fontSize: 32, fontWeight: FontWeight.bold, letterSpacing: 4)),
          const SizedBox(height: 8),
          Text('Paired with ${shortNodeId(res['serverNodeId']?.toString())}. '
              'The other device shows the same verification code in its pairing panel. If it differs, remove this device immediately.'
              '${res['identityPinned'] == true ? '' : '\n\nThis peer is a legacy desktop node: it does not pin an identity key, so it must be re-paired with a code after a restart.'}'),
        ]),
        actions: [
          TextButton(
            onPressed: () async {
              Navigator.pop(c);
              await _lan.removePeer(res['serverNodeId'] as String);
              _snack('Pairing removed.');
            },
            child: const Text('CODES DIFFER — REMOVE'),
          ),
          ElevatedButton(
            onPressed: () async {
              Navigator.pop(c);
              await _sync(res['serverNodeId'] as String, res['peerAddress'] as String);
            },
            child: const Text('MATCH — SYNC NOW'),
          ),
        ],
      ),
    );
    await _reload();
  }

  Future<void> _sync(String nodeId, String address) async {
    setState(() => _busyPeer = nodeId);
    final r = await _lan.syncWithPeer(address, expectedPeerNodeId: nodeId);
    if (!mounted) return;
    setState(() => _busyPeer = null);
    _snack(
      r.success
          ? 'Synced: ${r.eventsSent} sent, ${r.eventsReceived} received'
              '${r.eventsRejected > 0 ? ', ${r.eventsRejected} rejected by peer' : ''}'
              '${r.divergencesFlagged > 0 ? ', ${r.divergencesFlagged} conflicts flagged' : ''}'
          : 'Sync failed: ${r.errorMessage}',
      error: !r.success,
    );
    await _reload();
  }

  Future<void> _confirm(String title, String body, Future<void> Function() action) async {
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
    if (ok == true) await action();
  }

  @override
  Widget build(BuildContext context) {
    final id = NodeIdentity();
    final net = NetworkController();
    final dormant = AppSettings().mode == DutyMode.dormant;
    final code = _lan.pairingPin;
    final authorizedIds = _peers.map((p) => p['node_id']).toSet();

    return Scaffold(
      appBar: AppBar(title: const Text('DEVICES & SYNC')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        if (dormant)
          const Card(
            color: TacticalTheme.surfaceVariant,
            child: ListTile(
              leading: Icon(Icons.portable_wifi_off),
              title: Text('DORMANT mode: networking is off'),
              subtitle: Text('Switch to FIELD or EMERGENCY on the home screen to pair or sync.'),
            ),
          ),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('THIS DEVICE', style: TextStyle(color: TacticalTheme.textSecondary, fontSize: 11, fontWeight: FontWeight.bold)),
              const SizedBox(height: 6),
              SelectableText(id.isInitialized ? id.nodeId : '—', style: const TextStyle(fontSize: 12)),
              Text('Fingerprint ${id.isInitialized ? id.fingerprint : '—'}',
                  style: const TextStyle(color: TacticalTheme.textSecondary, fontSize: 12)),
              const SizedBox(height: 4),
              Text(
                net.localIps.isEmpty
                    ? 'No Wi-Fi/hotspot address — join the same network as the other device.'
                    : 'Address: ${net.localIps.map((ip) => '$ip:${_lan.port}').join(', ')}',
                key: const Key('local_address'),
                style: const TextStyle(fontSize: 12),
              ),
              Text('Bluetooth discovery: ${_bleLabel(BleMeshService().lastScanStatus)}',
                  style: const TextStyle(color: TacticalTheme.textSecondary, fontSize: 12)),
              const SizedBox(height: 8),
              Wrap(spacing: 8, runSpacing: 8, children: [
                if (code.isEmpty)
                  ElevatedButton.icon(
                    key: const Key('generate_code'),
                    onPressed: dormant
                        ? null
                        : () async {
                            await NetworkController().applyMode();
                            setState(() => _lan.generatePairingCode());
                          },
                    icon: const Icon(Icons.qr_code_2),
                    label: const Text('GENERATE PAIRING CODE'),
                  )
                else
                  OutlinedButton(onPressed: () => setState(_lan.cancelPairingCode), child: const Text('CANCEL CODE')),
                OutlinedButton.icon(
                  onPressed: _enableBluetooth,
                  icon: const Icon(Icons.bluetooth),
                  label: const Text('ENABLE BLUETOOTH DISCOVERY'),
                ),
              ]),
              if (code.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(code, key: const Key('pairing_code'), style: const TextStyle(fontSize: 30, fontWeight: FontWeight.bold, letterSpacing: 3)),
                Text('Valid ${_lan.pairingCodeSecondsLeft} s • single use • enter it on the other device. '
                    'Never share it by radio or message.',
                    style: const TextStyle(color: TacticalTheme.textSecondary, fontSize: 12)),
              ],
            ]),
          ),
        ),
        const SizedBox(height: 8),
        ElevatedButton.icon(
          key: const Key('pair_with_device'),
          onPressed: dormant ? null : () => _pairDialog(),
          icon: const Icon(Icons.link),
          label: const Text('PAIR WITH ANOTHER DEVICE'),
        ),
        const SizedBox(height: 16),
        const Text('NEARBY (not paired)', style: TextStyle(color: TacticalTheme.textSecondary, fontWeight: FontWeight.bold)),
        ..._discovered.where((d) => !authorizedIds.contains(d.nodeId)).map((d) => ListTile(
              leading: Icon(d.medium == 'BLE' ? Icons.bluetooth : Icons.wifi),
              title: Text(shortNodeId(d.nodeId)),
              subtitle: Text(d.ipAddress.isEmpty ? 'no reachable address' : '${d.ipAddress}:${d.port} • ${d.medium}'),
              trailing: TextButton(
                onPressed: d.ipAddress.isEmpty || dormant ? null : () => _pairDialog(host: '${d.ipAddress}:${d.port}'),
                child: const Text('PAIR'),
              ),
            )),
        if (_discovered.where((d) => !authorizedIds.contains(d.nodeId)).isEmpty)
          const Padding(
            padding: EdgeInsets.all(8),
            child: Text('No unpaired devices discovered.', style: TextStyle(color: TacticalTheme.textMuted)),
          ),
        const SizedBox(height: 16),
        const Text('PAIRED DEVICES', style: TextStyle(color: TacticalTheme.textSecondary, fontWeight: FontWeight.bold)),
        if (_peers.isEmpty)
          const Padding(
            padding: EdgeInsets.all(8),
            child: Text('No paired devices. Clinical data is only exchanged with paired devices.',
                style: TextStyle(color: TacticalTheme.textMuted)),
          ),
        ..._peers.map(_peerTile),
        if (net.status.lastEvent != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text('Last network event: ${net.status.lastEvent}', style: const TextStyle(color: TacticalTheme.textMuted, fontSize: 11)),
          ),
      ]),
    );
  }

  Widget _peerTile(Map<String, dynamic> p) {
    final nodeId = p['node_id'] as String;
    final revoked = (p['revoked'] as int? ?? 0) != 0;
    final pinned = p['identity_public_key'] != null;
    final address = '${p['address']}:${p['port']}';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(revoked ? Icons.block : Icons.verified_user, color: revoked ? TacticalTheme.triageRed : TacticalTheme.triageGreen),
            const SizedBox(width: 8),
            Expanded(child: Text(shortNodeId(nodeId), style: const TextStyle(fontWeight: FontWeight.bold))),
            Text(revoked ? 'REVOKED' : 'PAIRED', style: TextStyle(color: revoked ? TacticalTheme.triageRed : TacticalTheme.triageGreen, fontSize: 11)),
          ]),
          Text('$address • ${pinned ? 'identity key pinned' : 'legacy peer (re-pair after restart)'}',
              style: const TextStyle(color: TacticalTheme.textSecondary, fontSize: 12)),
          Text('Last sync: ${p['last_sync_utc'] == null ? 'never' : formatUtcDateTime(p['last_sync_utc'] as String)}'
              '${(p['retry_count'] as int? ?? 0) > 0 ? ' • ${p['retry_count']} failed attempts' : ''}',
              style: const TextStyle(color: TacticalTheme.textMuted, fontSize: 11)),
          Wrap(spacing: 4, children: [
            if (!revoked)
              TextButton(
                onPressed: _busyPeer != null ? null : () => _sync(nodeId, address),
                child: Text(_busyPeer == nodeId ? 'SYNCING…' : 'SYNC NOW'),
              ),
            if (!revoked)
              TextButton(
                onPressed: () => _confirm('Revoke ${shortNodeId(nodeId)}?',
                    'The device can no longer sync with this phone. Its open sessions are closed immediately.',
                    () => _lan.revokePeer(nodeId)),
                child: const Text('REVOKE', style: TextStyle(color: TacticalTheme.triageRed)),
              ),
            TextButton(
              onPressed: () => _confirm('Remove ${shortNodeId(nodeId)}?',
                  'The pairing is deleted. Records already received from it are kept.', () => _lan.removePeer(nodeId)),
              child: const Text('REMOVE'),
            ),
          ]),
        ]),
      ),
    );
  }

  static String _bleLabel(BleStartStatus? s) => switch (s) {
        BleStartStatus.started => 'scanning',
        BleStartStatus.bluetoothOff => 'Bluetooth is off',
        BleStartStatus.permissionDenied => 'permission needed',
        BleStartStatus.unsupported => 'not supported on this device',
        BleStartStatus.unavailable => 'unavailable',
        null => 'not started',
      };
}
