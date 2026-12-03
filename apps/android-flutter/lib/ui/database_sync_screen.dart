import 'dart:async';

import 'package:flutter/material.dart';

import '../core/gateway/internet_gateway.dart';
import '../core/settings/app_settings.dart';
import '../core/storage/database_helper.dart';
import '../core/sync/lan_sync_service.dart';
import '../core/sync/network_controller.dart';
import 'theme.dart';
import 'widgets/format.dart';
import 'widgets/internet_sync_section.dart';

/// Database sync status: what is stored on this phone, what is still waiting to be sent,
/// when each device last synced, and a button to sync with every nearby phone now.
class DatabaseSyncScreen extends StatefulWidget {
  const DatabaseSyncScreen({super.key});
  @override
  State<DatabaseSyncScreen> createState() => _DatabaseSyncScreenState();
}

class _DatabaseSyncScreenState extends State<DatabaseSyncScreen> {
  final _db = DatabaseHelper();
  final _net = NetworkController();
  final List<StreamSubscription> _subs = [];
  Timer? _tick;
  int _events = 0;
  int _patients = 0;
  int _outbox = 0;
  List<Map<String, dynamic>> _peers = [];
  bool _syncingAll = false;

  @override
  void initState() {
    super.initState();
    _subs.add(_net.syncResults.listen((_) => _load()));
    _subs.add(LanSyncService().peersChanged.listen((_) => _load()));
    _subs.add(InternetGateway().statusStream.listen((_) => _load()));
    _tick = Timer.periodic(const Duration(seconds: 5), (_) => _load());
    _load();
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    _tick?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final events = await _db.getEventCount();
    final outbox = await _db.getOutboxCount();
    final patients = (await (await _db.getDatabase())
            .rawQuery("SELECT COUNT(DISTINCT entity_id) AS c FROM events WHERE event_type = 'PATIENT_CREATED'"))
        .first['c'] as int;
    final peers = await _db.getPeers();
    if (!mounted) return;
    setState(() {
      _events = events;
      _outbox = outbox;
      _patients = patients;
      _peers = peers;
    });
  }

  Future<void> _syncAll() async {
    setState(() => _syncingAll = true);
    final ids = <String>{
      ..._peers
          .where((p) => (p['revoked'] as int? ?? 0) == 0)
          .map((p) => p['node_id'] as String)
          .where(_net.isNearby), // devices that are away cannot answer; they sync when back
    };
    for (final id in ids) {
      await _net.syncNow(id);
    }
    await _net.tick(); // also picks up nearby phones not yet known
    await InternetGateway().syncNow(); // and the internet, if this phone is online
    if (!mounted) return;
    setState(() => _syncingAll = false);
    await _load();
    final last = _net.syncLog.where((e) => e.time.isAfter(DateTime.now().subtract(const Duration(minutes: 2)))).toList();
    final ok = last.where((e) => e.success).length;
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(last.isEmpty
            ? 'No nearby phones to sync with.'
            : 'Synced with $ok of ${last.map((e) => e.peerNodeId).toSet().length} phones.'),
      ));
    }
  }

  @override
  Widget build(BuildContext context) {
    final dormant = AppSettings().mode == DutyMode.dormant;
    return Scaffold(
      appBar: AppBar(title: const Text('DATABASE SYNC')),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView(padding: const EdgeInsets.all(16), children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('THIS PHONE\'S DATABASE', style: TextStyle(color: TacticalTheme.textSecondary, fontSize: 11, fontWeight: FontWeight.bold)),
                const SizedBox(height: 10),
                Wrap(spacing: 28, runSpacing: 10, children: [
                  _metric('Casualties', '$_patients', key: const Key('db_patients')),
                  _metric('Records', '$_events', key: const Key('db_events')),
                  _metric('Waiting to send', '$_outbox', warn: _outbox > 0, key: const Key('db_outbox')),
                ]),
                const SizedBox(height: 10),
                Text(
                  dormant
                      ? 'DORMANT: syncing is off.'
                      : 'Auto sync runs every ${NetworkController.tickInterval.inSeconds} s with all nearby PeerScribe phones, '
                          'and at once when a record is added or a phone comes into range.',
                  style: const TextStyle(color: TacticalTheme.textMuted, fontSize: 12),
                ),
                const SizedBox(height: 6),
                Row(children: [
                  Icon(InternetGateway().status.online ? Icons.cloud_done : Icons.cloud_off,
                      size: 16, color: InternetGateway().status.online ? TacticalTheme.triageGreen : TacticalTheme.textMuted),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text('Internet: ${gatewaySummary(InternetGateway().status)}',
                        key: const Key('db_internet'), style: const TextStyle(fontSize: 12)),
                  ),
                ]),
                const SizedBox(height: 10),
                ElevatedButton.icon(
                  key: const Key('sync_all_now'),
                  style: ElevatedButton.styleFrom(backgroundColor: TacticalTheme.primary, foregroundColor: Colors.black),
                  onPressed: dormant || _syncingAll ? null : _syncAll,
                  icon: _syncingAll
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.sync),
                  label: Text(_syncingAll ? 'SYNCING…' : 'SYNC ALL NOW', style: const TextStyle(fontWeight: FontWeight.bold)),
                ),
              ]),
            ),
          ),
          const SizedBox(height: 12),
          const Text('DEVICES', style: TextStyle(color: TacticalTheme.textSecondary, fontWeight: FontWeight.bold)),
          if (_peers.isEmpty)
            const Padding(
              padding: EdgeInsets.all(12),
              child: Text('No other phone has synced with this one yet.', style: TextStyle(color: TacticalTheme.textMuted)),
            ),
          ...(List<Map<String, dynamic>>.of(_peers)
                ..sort((a, b) => (_net.isNearby(b['node_id'] as String) ? 1 : 0)
                    .compareTo(_net.isNearby(a['node_id'] as String) ? 1 : 0)))
              .map((p) {
            final id = p['node_id'] as String;
            final blocked = (p['revoked'] as int? ?? 0) != 0;
            final last = DateTime.tryParse(p['last_sync_utc']?.toString() ?? '');
            final medium = p['medium']?.toString() ?? '';
            final nearby = _net.isNearby(id);
            final failures = p['retry_count'] as int? ?? 0;
            final lastSync = last == null ? 'Never synced' : 'Last sync ${formatAge(DateTime.now().toUtc().difference(last.toUtc()))}';
            return ListTile(
              key: Key('db_device_$id'),
              contentPadding: EdgeInsets.zero,
              leading: Icon(nearby ? (medium == 'BLE' ? Icons.bluetooth : Icons.wifi) : Icons.phonelink_off,
                  color: blocked ? TacticalTheme.triageRed : (nearby ? TacticalTheme.primary : TacticalTheme.textMuted)),
              title: Text(shortNodeId(id)),
              subtitle: Text(
                blocked
                    ? 'Blocked'
                    : nearby
                        ? 'Nearby • $lastSync${failures > 0 ? ' • retrying' : ''}'
                        : 'Not nearby • $lastSync',
                style: const TextStyle(fontSize: 12),
              ),
              trailing: _net.isSyncing(id) ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : null,
            );
          }),
          const SizedBox(height: 12),
          const Text('RECENT TRANSFERS', style: TextStyle(color: TacticalTheme.textSecondary, fontWeight: FontWeight.bold)),
          if (_net.syncLog.isEmpty)
            const Padding(
              padding: EdgeInsets.all(12),
              child: Text('No transfers yet.', style: TextStyle(color: TacticalTheme.textMuted)),
            ),
          ..._net.syncLog.take(20).map((e) => ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: Icon(e.transport == 'BLUETOOTH' ? Icons.bluetooth : Icons.wifi,
                    size: 18, color: e.success ? TacticalTheme.triageGreen : TacticalTheme.triageRed),
                title: Text(
                  '${shortNodeId(e.peerNodeId)}: ${e.success ? '${e.sent} sent, ${e.received} received' : 'failed'}',
                  style: const TextStyle(fontSize: 12),
                ),
                subtitle: Text(
                  '${formatClock(e.time)}${e.success ? '' : ' • ${e.message ?? ''}'}',
                  style: const TextStyle(fontSize: 11),
                ),
              )),
        ]),
      ),
    );
  }

  Widget _metric(String label, String value, {bool warn = false, Key? key}) => Column(
        key: key,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(value,
              style: TextStyle(color: warn ? TacticalTheme.triageYellow : Colors.white, fontSize: 22, fontWeight: FontWeight.bold)),
          Text(label, style: const TextStyle(color: TacticalTheme.textMuted, fontSize: 11)),
        ],
      );
}
