import 'dart:async';

import 'package:flutter/material.dart';

import '../core/clinical/patient_projection.dart';
import '../core/clinical/patient_repository.dart';
import '../core/protocol/event_factory.dart';
import '../core/protocol/roles.dart';
import '../core/settings/app_settings.dart';
import '../core/storage/database_helper.dart';
import '../core/sync/lan_sync_service.dart';
import '../core/sync/network_controller.dart';
import '../core/sync/sync_manager.dart';
import 'casualty_dossier.dart';
import 'peers_screen.dart';
import 'settings_screen.dart';
import 'theme.dart';
import 'widgets/format.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final DatabaseHelper _db = DatabaseHelper();
  final PatientRepository _repo = PatientRepository();
  final TextEditingController _search = TextEditingController();
  final List<StreamSubscription> _subs = [];

  Map<String, dynamic> _operation = {};
  List<ProjectedPatient> _patients = [];
  int _outboxCount = 0;
  int _authorizedPeers = 0;
  bool _isLoading = true;
  bool _creating = false;
  String? _loadError;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _subs.add(SyncManager().syncStatusStream.listen((_) => _refresh()));
    _subs.add(LanSyncService().peersChanged.listen((_) => _refresh()));
    _refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    for (final s in _subs) {
      s.cancel();
    }
    _search.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      NetworkController().applyMode().then((_) => _refresh());
    }
  }

  Future<void> _refresh() async {
    try {
      final op = await _db.getActiveOperation();
      final patients = await _repo.loadAll();
      final outbox = await _db.getOutboxCount();
      final peers = await _db.getPeers(includeRevoked: false);
      if (!mounted) return;
      setState(() {
        _operation = op;
        _patients = patients;
        _outboxCount = outbox;
        _authorizedPeers = peers.length;
        _isLoading = false;
        _loadError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _loadError = 'Could not read local records (${e.runtimeType}).';
      });
    }
  }

  Future<void> _createNewPatient() async {
    if (_creating) return;
    setState(() => _creating = true);
    try {
      final id = await _repo.createPatient();
      await _refresh();
      if (!mounted) return;
      await Navigator.push(context, MaterialPageRoute(builder: (_) => CasualtyDossierScreen(patientId: id)));
      await _refresh();
    } on EventAuthorizationException catch (e) {
      _snack(e.message);
    } catch (e) {
      _snack('Could not create casualty (${e.runtimeType}).');
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }

  void _snack(String m) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  Future<void> _setMode(DutyMode mode) async {
    await AppSettings().setMode(mode);
    await NetworkController().applyMode();
    if (!mounted) return;
    setState(() {});
    _snack(mode == DutyMode.dormant
        ? 'DORMANT: sync server, discovery and Bluetooth stopped.'
        : '${mode.name.toUpperCase()} mode: networking active.');
  }

  Widget _buildModeBadge() {
    final mode = AppSettings().mode;
    final color = mode == DutyMode.dormant
        ? TacticalTheme.triageUnassessed
        : mode == DutyMode.emergency
            ? TacticalTheme.triageRed
            : TacticalTheme.primary;
    return PopupMenuButton<DutyMode>(
      tooltip: 'Duty mode',
      onSelected: _setMode,
      itemBuilder: (_) => const [
        PopupMenuItem(value: DutyMode.field, child: Text('FIELD (networking on)')),
        PopupMenuItem(value: DutyMode.emergency, child: Text('EMERGENCY (networking on)')),
        PopupMenuItem(value: DutyMode.dormant, child: Text('DORMANT (all radios off)')),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.2),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: color),
        ),
        child: Text(mode.name.toUpperCase(), style: TextStyle(color: color, fontSize: 12, fontWeight: FontWeight.bold)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final visible = PatientRepository.search(_patients, _search.text);
    final conflicts = _patients.where((p) => p.hasConflict).length;

    return Scaffold(
      appBar: AppBar(
        title: const Text('PEERSCRIBE'),
        actions: [
          Center(child: _buildModeBadge()),
          IconButton(
            tooltip: 'Settings',
            icon: const Icon(Icons.settings),
            onPressed: () async {
              await Navigator.push(context, MaterialPageRoute(builder: (_) => const SettingsScreen()));
              await _refresh();
              if (mounted) setState(() {});
            },
          ),
        ],
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: _refresh,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.all(16),
                children: [
                  if (_loadError != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(_loadError!, style: const TextStyle(color: TacticalTheme.triageRed)),
                    ),
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(_operation['name']?.toString() ?? 'Operation',
                            style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold)),
                        const SizedBox(height: 4),
                        Text('Role: ${roleLabel(AppSettings().role)}',
                            style: const TextStyle(color: TacticalTheme.textSecondary, fontSize: 12)),
                        const SizedBox(height: 12),
                        Wrap(spacing: 24, runSpacing: 8, children: [
                          _metric('Waiting to sync', '$_outboxCount events'),
                          _metric('Triage conflicts', '$conflicts', warn: conflicts > 0),
                          _metric('Paired devices', '$_authorizedPeers'),
                        ]),
                      ]),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Wrap(spacing: 12, runSpacing: 8, children: [
                    ElevatedButton.icon(
                      key: const Key('new_casualty'),
                      style: ElevatedButton.styleFrom(
                          backgroundColor: TacticalTheme.primary, foregroundColor: Colors.black),
                      onPressed: _creating ? null : _createNewPatient,
                      icon: const Icon(Icons.person_add_alt_1),
                      label: const Text('NEW CASUALTY', style: TextStyle(fontWeight: FontWeight.bold)),
                    ),
                    OutlinedButton.icon(
                      onPressed: () async {
                        await Navigator.push(context, MaterialPageRoute(builder: (_) => const PeersScreen()));
                        await _refresh();
                      },
                      icon: const Icon(Icons.sync),
                      label: const Text('DEVICES & SYNC', style: TextStyle(fontWeight: FontWeight.bold)),
                    ),
                  ]),
                  const SizedBox(height: 16),
                  TextField(
                    key: const Key('patient_search'),
                    controller: _search,
                    onChanged: (_) => setState(() {}),
                    decoration: InputDecoration(
                      prefixIcon: const Icon(Icons.search),
                      hintText: 'Search tag, triage, notes, allergies…',
                      border: const OutlineInputBorder(),
                      isDense: true,
                      suffixIcon: _search.text.isEmpty
                          ? null
                          : IconButton(
                              icon: const Icon(Icons.clear),
                              onPressed: () => setState(() => _search.clear()),
                            ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text('CASUALTIES (${visible.length}${_search.text.isEmpty ? '' : ' of ${_patients.length}'})',
                      style: const TextStyle(color: TacticalTheme.textSecondary, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 8),
                  if (visible.isEmpty)
                    Container(
                      padding: const EdgeInsets.all(28),
                      decoration: BoxDecoration(
                        color: TacticalTheme.surface,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: TacticalTheme.border),
                      ),
                      child: Text(
                        _patients.isEmpty ? 'No casualties recorded yet.' : 'No casualty matches "${_search.text}".',
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: TacticalTheme.textMuted),
                      ),
                    )
                  else
                    ...visible.map(_patientTile),
                ],
              ),
            ),
    );
  }

  Widget _patientTile(ProjectedPatient p) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        key: Key('patient_${p.patientId}'),
        leading: CircleAvatar(radius: 8, backgroundColor: TacticalTheme.getTriageColor(p.activeTriage)),
        title: Wrap(spacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
          Text(p.ephemeralId, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
          if (p.hasConflict) _chip('CONFLICT', TacticalTheme.triageConflict),
          if (p.photos.isNotEmpty) const Icon(Icons.photo_camera, size: 14, color: TacticalTheme.primary),
        ]),
        subtitle: Text('${p.triageDisplayLabel} • updated ${formatUtcTime(p.updatedAtUtc)} UTC',
            style: const TextStyle(color: TacticalTheme.textMuted, fontSize: 12)),
        trailing: const Icon(Icons.chevron_right),
        onTap: () async {
          await Navigator.push(context, MaterialPageRoute(builder: (_) => CasualtyDossierScreen(patientId: p.patientId)));
          await _refresh();
        },
      ),
    );
  }

  Widget _chip(String t, Color c) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(border: Border.all(color: c), borderRadius: BorderRadius.circular(4)),
        child: Text(t, style: TextStyle(color: c, fontSize: 10, fontWeight: FontWeight.bold)),
      );

  Widget _metric(String label, String value, {bool warn = false}) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(value,
              style: TextStyle(
                  color: warn ? TacticalTheme.triageRed : Colors.white, fontSize: 14, fontWeight: FontWeight.bold)),
          Text(label, style: const TextStyle(color: TacticalTheme.textMuted, fontSize: 11)),
        ],
      );
}
