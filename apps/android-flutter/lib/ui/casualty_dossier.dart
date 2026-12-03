import 'dart:convert';

import 'package:flutter/material.dart';

import '../core/ai/clinical_voice_extractor.dart';
import '../core/clinical/allergy_checker.dart';
import '../core/clinical/patient_projection.dart';
import '../core/identity/node_identity.dart';
import '../core/location/gps_service.dart';
import '../core/media/camera_photo_service.dart';
import '../core/protocol/event_factory.dart';
import '../core/protocol/event_model.dart';
import '../core/protocol/roles.dart';
import '../core/settings/app_settings.dart';
import '../core/storage/database_helper.dart';
import '../core/storage/personal_vault_store.dart';
import 'divergence_modal.dart';
import 'forms/clinical_forms.dart';
import 'search_heatmap.dart';
import 'theme.dart';
import 'widgets/dialogs.dart';
import 'widgets/format.dart';

class CasualtyDossierScreen extends StatefulWidget {
  final String patientId;
  final EventFactory? factory;

  const CasualtyDossierScreen({super.key, required this.patientId, this.factory});

  @override
  State<CasualtyDossierScreen> createState() => _CasualtyDossierScreenState();
}

class _CasualtyDossierScreenState extends State<CasualtyDossierScreen> {
  ProjectedPatient? _patient;
  List<PeerScribeEvent> _timeline = [];
  bool _isLoading = true;
  bool _busy = false;

  EventFactory get _factory => widget.factory ?? EventFactory();
  ResponderRole get _role => AppSettings().role;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final events = await DatabaseHelper().getEventsForPatient(widget.patientId);
    if (!mounted) return;
    setState(() {
      _timeline = List.of(events)..sort((a, b) => b.lamportTimestamp.compareTo(a.lamportTimestamp));
      _patient = ProjectedPatient.project(events);
      _isLoading = false;
    });
  }

  void _snack(String m, {Color? color}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m), backgroundColor: color));
  }

  /// Records a signed event; RBAC is enforced by the factory before anything is written.
  Future<bool> _record(String type, Map<String, dynamic> payload, {String success = 'Saved'}) async {
    setState(() => _busy = true);
    try {
      await _factory.record(entityId: widget.patientId, eventType: type, payload: payload);
      await _load();
      _snack(success);
      return true;
    } on EventAuthorizationException catch (e) {
      _snack(e.message, color: TacticalTheme.triageRed);
      return false;
    } catch (e) {
      _snack('Not saved (${e.runtimeType})', color: TacticalTheme.triageRed);
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  bool _guard(String eventType) {
    final ok = canRolePerformEvent(wireRole(_role), eventType);
    if (!ok) _snack('Role ${roleLabel(_role)} is not authorised for this action.', color: TacticalTheme.triageRed);
    return ok;
  }

  Future<void> _triage() async {
    if (!_guard('TRIAGE_STATUS_CHANGED')) return;
    final age = int.tryParse(_patient?.details['estimated_age']?.toString() ?? '');
    final r = await showTriageForm(context, pediatricDefault: age != null && age >= 1 && age <= 8);
    if (r != null) await _record('TRIAGE_STATUS_CHANGED', r, success: 'Triage ${r['triage_category']} recorded');
  }

  /// Rename the casualty's title after creation (synced like any other change).
  Future<void> _rename() async {
    if (!_guard('PATIENT_UPDATED')) return;
    final current = _patient?.title ?? '';
    final v = await showDialog<String>(
      context: context,
      builder: (_) => TextPromptDialog(
        title: 'Rename casualty',
        message: 'Tag ${_patient?.ephemeralId ?? ''} stays the same.',
        hint: 'e.g. Bus crash – driver',
        initialValue: current,
        confirmLabel: 'SAVE',
        fieldKey: const Key('rename_field'),
        confirmKey: const Key('rename_save'),
        validator: (v) => v.isEmpty
            ? 'Enter a title'
            : v.length > 60
                ? 'Keep it under 60 characters'
                : null,
      ),
    );
    if (v == null || v == current) return;
    await _record('PATIENT_UPDATED', {'title': v}, success: 'Renamed to "$v"');
  }

  Future<void> _vitals() async {
    if (!_guard('VITALS_RECORDED')) return;
    final r = await showVitalsForm(context);
    if (r != null) await _record('VITALS_RECORDED', r, success: 'Vitals recorded');
  }

  Future<void> _observation() async {
    if (!_guard('OBSERVATION_RECORDED')) return;
    final r = await showObservationForm(context);
    if (r == null) return;
    final extraction = r.remove('_extraction') as VoiceExtraction?;
    if (!await _record('OBSERVATION_RECORDED', r, success: 'Voice note saved')) return;
    if (extraction == null) return;

    // Values found in the note, confirmed by the responder in the form.
    final saved = <String>[];
    final skipped = <String>[];
    Future<void> save(String type, Map<String, dynamic> payload, String label) async {
      try {
        await _factory.record(entityId: widget.patientId, eventType: type, payload: payload);
        saved.add(label);
      } on EventAuthorizationException {
        skipped.add('$label (role not allowed)');
      } catch (_) {
        skipped.add(label);
      }
    }

    if (extraction.hasVitals) {
      final (vitals, errors) = validateVitals(extraction.vitalsAsText(), avpu: extraction.avpu);
      if (errors.isEmpty && vitals.isNotEmpty) {
        await save('VITALS_RECORDED', {...vitals, 'source': 'VOICE_NOTE_EXTRACTION'}, 'vitals');
      } else if (errors.isNotEmpty) {
        skipped.add('vitals (${errors.first})');
      }
    }
    for (final i in extraction.injuries) {
      await save('INJURY_RECORDED', {'description': i, 'source': 'VOICE_NOTE_EXTRACTION'}, 'injury');
    }
    for (final a in extraction.allergies) {
      await save('ALLERGY_RECORDED', {'allergy': a, 'source': 'VOICE_NOTE_EXTRACTION'}, 'allergy "$a"');
    }
    await _load();
    if (saved.isNotEmpty || skipped.isNotEmpty) {
      _snack([
        if (saved.isNotEmpty) 'Also saved: ${saved.join(', ')}',
        if (skipped.isNotEmpty) 'Not saved: ${skipped.join(', ')}',
      ].join('. '), color: skipped.isEmpty ? TacticalTheme.triageGreen : null);
    }
  }

  Future<void> _allergy() async {
    if (!_guard('ALLERGY_RECORDED')) return;
    final r = await showAllergyForm(context);
    if (r != null) await _record('ALLERGY_RECORDED', r, success: 'Allergy documented');
  }

  Future<void> _injury() async {
    if (!_guard('INJURY_RECORDED')) return;
    final r = await showInjuryForm(context);
    if (r != null) await _record('INJURY_RECORDED', r, success: 'Injury recorded');
  }

  Future<void> _details() async {
    if (!_guard('PATIENT_UPDATED')) return;
    final r = await showDetailsForm(context, _patient?.details ?? {});
    if (r != null) await _record('PATIENT_UPDATED', r, success: 'Details updated');
  }

  Future<void> _medication() async {
    if (!_guard('MEDICATION_RECORDED')) return;
    final r = await showMedicationForm(context);
    if (r == null || !mounted) return;
    final conflict = AllergyChecker.check(r['drug_name'] as String, _patient?.knownAllergies ?? const []);
    if (conflict != null) {
      final override = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          backgroundColor: TacticalTheme.surface,
          title: const Text('ALLERGY CONFLICT', style: TextStyle(color: TacticalTheme.triageRed)),
          content: Text('${conflict.reason}\n\nRecord anyway?'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('CANCEL')),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: TacticalTheme.triageRed),
              onPressed: () => Navigator.pop(c, true),
              child: const Text('RECORD WITH OVERRIDE'),
            ),
          ],
        ),
      );
      if (override != true) return;
      r['allergy_override'] = {'allergy': conflict.allergy, 'reason': conflict.reason};
    }
    await _record('MEDICATION_RECORDED', r, success: '${r['drug_name']} recorded');
  }

  Future<void> _photo() async {
    if (!_guard('PHOTO_ATTACHED')) return;
    final caption = await showDialog<String>(
      context: context,
      builder: (_) => const TextPromptDialog(
        title: 'Photo caption',
        hint: 'e.g. left forearm laceration',
        confirmLabel: 'OPEN CAMERA',
      ),
    );
    if (caption == null) return;
    final out = await CameraPhotoService().capture(photoType: 'WOUND', caption: caption);
    switch (out.status) {
      case CaptureStatus.captured:
        await _record('PHOTO_ATTACHED', out.photo!.toPayload(), success: 'Photo attached');
      case CaptureStatus.cancelled:
        break;
      case CaptureStatus.permissionDenied:
      case CaptureStatus.tooLarge:
      case CaptureStatus.unavailable:
        _snack(out.message ?? 'Camera unavailable', color: TacticalTheme.triageRed);
    }
  }

  Future<void> _location() async {
    if (!_guard('LOCATION_OBSERVED')) return;
    setState(() => _busy = true);
    final res = await GpsService().getCurrentFix();
    if (!mounted) return;
    setState(() => _busy = false);
    if (res.fix == null) {
      _snack(switch (res.failure!) {
        LocationFailure.permissionDenied => 'Location permission denied.',
        LocationFailure.providerDisabled => 'Location is turned off on this device.',
        LocationFailure.timeout => 'No location fix within 20 s. Try outdoors.',
        LocationFailure.unavailable => 'Location is unavailable on this device.',
      }, color: TacticalTheme.triageRed);
      return;
    }
    await _record('LOCATION_OBSERVED', res.fix!.toPayload(),
        success: 'Location recorded (± ${res.fix!.accuracyMeters.isFinite ? res.fix!.accuracyMeters.round() : '?'} m)');
  }

  Future<void> _vaultSnapshot() async {
    if (!_guard('VAULT_SNAPSHOT_ATTACHED')) return;
    Map<String, dynamic>? snap;
    try {
      snap = await PersonalVaultStore().buildEmergencySnapshot();
    } catch (e) {
      _snack('Personal vault unavailable (${e.runtimeType})', color: TacticalTheme.triageRed);
      return;
    }
    if (snap == null) {
      _snack('No personal health profile configured on this device (Settings → Personal health profile).');
      return;
    }
    if (!mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Disclose emergency profile?'),
        content: Text('This attaches blood group ${snap!['blood_group'] ?? 'unknown'}, '
            '${(snap['allergies'] as List).length} allergies and ${(snap['critical_conditions'] as List).length} '
            'conditions from THIS DEVICE\'s owner to the casualty record. It will sync to paired devices.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('CANCEL')),
          ElevatedButton(onPressed: () => Navigator.pop(c, true), child: const Text('DISCLOSE')),
        ],
      ),
    );
    if (ok == true) await _record('VAULT_SNAPSHOT_ATTACHED', snap, success: 'Emergency profile attached');
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    final p = _patient;
    if (p == null) return const Scaffold(body: Center(child: Text('Patient not found')));
    final unresolved = p.divergenceFlags.where((f) => f['resolved'] != true).toList();

    return Scaffold(
      appBar: AppBar(
        title: Text(p.displayTitle, key: const Key('appbar_title'), overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: 'Search area',
            icon: const Icon(Icons.map_outlined),
            onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => SearchHeatmapView(patient: p))),
          ),
        ],
      ),
      body: AbsorbPointer(
        absorbing: _busy,
        child: ListView(padding: const EdgeInsets.all(16), children: [
          if (unresolved.isNotEmpty)
            Container(
              key: const Key('conflict_banner'),
              padding: const EdgeInsets.all(12),
              margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(
                color: TacticalTheme.triageConflict.withValues(alpha: 0.15),
                border: Border.all(color: TacticalTheme.triageConflict, width: 2),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(children: [
                const Icon(Icons.warning, color: TacticalTheme.triageConflict),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('Concurrent triage disagreement: ${p.divergentCategories.join(' vs ')}',
                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                ),
                ElevatedButton(
                  key: const Key('resolve_button'),
                  onPressed: () => showDialog(
                    context: context,
                    builder: (_) => DivergenceResolutionDialog(
                      patientId: widget.patientId,
                      divergenceFlag: unresolved.first,
                      onResolved: _load,
                      factory: widget.factory,
                    ),
                  ),
                  child: const Text('RESOLVE'),
                ),
              ]),
            ),
          _header(p),
          const SizedBox(height: 8),
          // PS-039: actions wrap onto several lines on narrow screens instead of overflowing.
          Wrap(spacing: 8, runSpacing: 8, children: [
            _action('TRIAGE', Icons.medical_services_outlined, _triage, 'act_triage'),
            _action('VITALS', Icons.monitor_heart_outlined, _vitals, 'act_vitals'),
            _action('VOICE NOTE', Icons.mic, _observation, 'act_note'),
            _action('ALLERGY', Icons.warning_amber, _allergy, 'act_allergy'),
            _action('INJURY', Icons.healing, _injury, 'act_injury'),
            _action('MEDS', Icons.medication_outlined, _medication, 'act_meds'),
            _action('PHOTO', Icons.camera_alt, _photo, 'act_photo'),
            _action('LOCATION', Icons.my_location, _location, 'act_location'),
            _action('DETAILS', Icons.edit, _details, 'act_details'),
            _action('VAULT', Icons.badge, _vaultSnapshot, 'act_vault'),
          ]),
          const SizedBox(height: 12),
          _section('TRIAGE HISTORY', p.triageHistory.reversed.map((t) => _line(
                '${t['category']}${t['event_type'] == 'DIVERGENCE_RESOLVED' ? ' (resolution)' : ''} • ${t['protocol'] ?? ''}',
                '${t['rationale'] ?? ''}\n${formatLocalDateTime(t['occurred_at_utc']?.toString())} • ${shortNodeId(t['actor_id']?.toString())}',
                color: TacticalTheme.getTriageColor('${t['category']}'),
              ))),
          _section('VITAL SIGNS', p.vitals.reversed.map((v) => _line(_vitalsSummary(v), formatLocalDateTime(v['timestamp']?.toString())))),
          _section('ALLERGIES', p.knownAllergies.map((a) => _line(a, '', color: TacticalTheme.triageRed))),
          _section('OBSERVATIONS', p.notes.reversed.map((n) => _line(
                n['text']?.toString() ?? '',
                '${_sourceLabel(n['source']?.toString())} • ${formatLocalDateTime(n['timestamp']?.toString())}',
              ))),
          _section('INJURIES', p.injuries.map((i) => _line('${i['body_region'] ?? ''}: ${i['description'] ?? ''}', formatLocalDateTime(i['timestamp']?.toString())))),
          _section('MEDICATIONS', p.medications.reversed.map((m) => _line(
                '${m['drug_name']} ${m['dosage'] ?? ''} ${m['route'] ?? ''}',
                '${m['allergy_override'] != null ? 'ALLERGY OVERRIDE • ' : ''}${formatLocalDateTime(m['timestamp']?.toString())}',
                color: m['allergy_override'] != null ? TacticalTheme.triageRed : null,
              ))),
          _section('LOCATIONS', p.locations.reversed.map((l) => _line(
                '${l['geohash'] ?? ''}  (${(l['latitude'] as num?)?.toStringAsFixed(5)}, ${(l['longitude'] as num?)?.toStringAsFixed(5)})',
                '± ${(l['accuracy_m'] as num?)?.round() ?? '?'} m • fix ${formatLocalDateTime(l['fix_time_utc']?.toString())}',
              ))),
          _photosSection(p),
          _section('AUDIT TRAIL', _timeline.map((e) => _line(
                e.eventType,
                '${shortNodeId(e.actorId)} • ${e.actorRole ?? 'no role'} • ${e.signature != null ? 'signed' : 'UNSIGNED (legacy peer)'} • L${e.lamportTimestamp}',
              ))),
        ]),
      ),
    );
  }

  /// Casualty heading: triage band with its START meaning, tag, identity details and origin.
  Widget _header(ProjectedPatient p) {
    final cat = p.activeTriage;
    final color = TacticalTheme.getTriageColor(cat);
    final on = TacticalTheme.onTriage(cat);
    final me = NodeIdentity().isInitialized ? NodeIdentity().nodeId : '';
    final d = p.details;
    final who = [
      if (d['name'] != null) d['name'].toString(),
      if (d['estimated_age'] != null) '~${d['estimated_age']} y',
      if (d['sex'] != null) d['sex'].toString(),
    ].join(' • ');
    return Card(
      key: const Key('casualty_header'),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10), side: BorderSide(color: color, width: 2)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Container(
          color: color,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Row(children: [
            Icon(TacticalTheme.triageIcon(cat), color: on, size: 32),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(TacticalTheme.triageLabel(cat),
                    key: const Key('triage_label'),
                    style: TextStyle(color: on, fontSize: 22, fontWeight: FontWeight.w900, letterSpacing: 0.5)),
                if (p.hasConflict)
                  Text(p.divergentCategories.join(' vs '), style: TextStyle(color: on, fontSize: 13, fontWeight: FontWeight.bold)),
              ]),
            ),
          ]),
        ),
        Padding(
          padding: const EdgeInsets.all(14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            InkWell(
              key: const Key('rename_title'),
              onTap: _rename,
              borderRadius: BorderRadius.circular(6),
              child: Row(children: [
                Expanded(
                  child: Text(p.displayTitle,
                      key: const Key('casualty_title'),
                      style: const TextStyle(color: Colors.white, fontSize: 24, fontWeight: FontWeight.bold, letterSpacing: 1)),
                ),
                const Icon(Icons.edit, size: 20, color: TacticalTheme.primary),
              ]),
            ),
            if (p.title != null)
              Text(p.ephemeralId, style: const TextStyle(color: TacticalTheme.textMuted, fontSize: 13, letterSpacing: 1)),
            if (who.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(who, style: const TextStyle(color: TacticalTheme.textPrimary, fontSize: 15)),
              ),
            if (d['description'] != null)
              Text(d['description'].toString(), style: const TextStyle(color: TacticalTheme.textSecondary, fontSize: 13)),
            const SizedBox(height: 8),
            Wrap(spacing: 14, runSpacing: 4, children: [
              _fact(Icons.schedule, 'Created ${formatLocalDateTime(p.createdAtUtc)}'),
              _fact(p.createdBy == me ? Icons.phone_android : Icons.call_received,
                  p.createdBy == me ? 'Created on this phone' : 'Received from ${shortNodeId(p.createdBy)}'),
              if (p.knownAllergies.isNotEmpty) _fact(Icons.warning_amber, 'Allergies: ${p.knownAllergies.join(', ')}', color: TacticalTheme.triageRed),
              if (p.vitals.isNotEmpty) _fact(Icons.monitor_heart, 'Last vitals ${formatLocalTime(p.vitals.last['timestamp']?.toString())}'),
            ]),
          ]),
        ),
      ]),
    );
  }

  /// Icon + text that wraps onto the next line on narrow phones instead of overflowing.
  Widget _fact(IconData icon, String text, {Color? color}) => Text.rich(
        TextSpan(children: [
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Padding(
              padding: const EdgeInsets.only(right: 4),
              child: Icon(icon, size: 14, color: color ?? TacticalTheme.textMuted),
            ),
          ),
          TextSpan(text: text),
        ]),
        style: TextStyle(color: color ?? TacticalTheme.textSecondary, fontSize: 12),
      );

  static String _sourceLabel(String? s) => switch (s) {
        'MANUAL_ENTRY' => 'typed',
        'SPEECH_RECOGNITION_REVIEWED' => 'dictated, reviewed',
        'VAULT_SNAPSHOT' => 'vault snapshot',
        _ => 'source unknown',
      };

  static String _vitalsSummary(Map<String, dynamic> v) {
    final parts = <String>[];
    void add(String k, String label, [String unit = '']) {
      if (v[k] != null) parts.add('$label ${v[k]}$unit');
    }

    add('respiratory_rate', 'RR');
    add('heart_rate', 'HR');
    add('spo2_percent', 'SpO₂', '%');
    if (v['systolic_bp'] != null) parts.add('BP ${v['systolic_bp']}/${v['diastolic_bp'] ?? '?'}');
    add('temperature_c', 'T', '°C');
    add('gcs', 'GCS');
    add('avpu', 'AVPU');
    return parts.join('  ');
  }

  Widget _action(String label, IconData icon, VoidCallback onTap, String key) => OutlinedButton.icon(
        key: Key(key),
        onPressed: _busy ? null : onTap,
        icon: Icon(icon, size: 16),
        label: Text(label, style: const TextStyle(fontSize: 12)),
      );

  Widget _section(String title, Iterable<Widget> children) {
    final list = children.toList();
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: const TextStyle(color: TacticalTheme.textSecondary, fontSize: 11, fontWeight: FontWeight.bold)),
          const SizedBox(height: 6),
          if (list.isEmpty) const Text('None recorded', style: TextStyle(color: TacticalTheme.textMuted, fontSize: 13)) else ...list,
        ]),
      ),
    );
  }

  Widget _line(String title, String subtitle, {Color? color}) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: TextStyle(color: color ?? Colors.white, fontSize: 13, fontWeight: FontWeight.w600)),
          if (subtitle.isNotEmpty) Text(subtitle, style: const TextStyle(color: TacticalTheme.textMuted, fontSize: 11)),
        ]),
      );

  Widget _photosSection(ProjectedPatient p) => _section(
        'PHOTOS',
        p.photos.map((ph) {
          final b64 = ph['image_base64']?.toString() ?? '';
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(
                width: 72,
                height: 72,
                child: b64.isEmpty
                    ? const Icon(Icons.image_not_supported)
                    : Image.memory(base64Decode(b64), fit: BoxFit.cover, errorBuilder: (_, __, ___) => const Icon(Icons.broken_image)),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _line(ph['caption']?.toString() ?? '',
                    '${ph['source'] == 'DEVICE_CAMERA' ? 'device camera' : 'source unknown'} • '
                    '${((ph['file_size_bytes'] as num? ?? 0) / 1024).toStringAsFixed(0)} KB • ${formatLocalDateTime(ph['timestamp']?.toString())}'),
              ),
            ]),
          );
        }),
      );
}
