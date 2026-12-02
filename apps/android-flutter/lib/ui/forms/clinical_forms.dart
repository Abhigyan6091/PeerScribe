import 'package:flutter/material.dart';

import '../../core/ai/clinical_voice_extractor.dart';
import '../../core/ai/speech_input_service.dart';
import '../../core/clinical/start_triage_engine.dart';
import '../theme.dart';

Future<T?> _sheet<T>(BuildContext context, Widget child) => showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      backgroundColor: TacticalTheme.surface,
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
        child: SafeArea(child: SingleChildScrollView(padding: const EdgeInsets.all(20), child: child)),
      ),
    );

Widget _title(String t) => Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Text(t, style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold)),
    );

Widget _errors(List<String> errors) => errors.isEmpty
    ? const SizedBox.shrink()
    : Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: errors
              .map((e) => Text('• $e', key: const Key('form_error'), style: const TextStyle(color: TacticalTheme.triageRed, fontSize: 12)))
              .toList(),
        ),
      );

Widget _submit(String label, VoidCallback onPressed, {Key? key}) => Padding(
      padding: const EdgeInsets.only(top: 16),
      child: ElevatedButton(
        key: key,
        style: ElevatedButton.styleFrom(
          backgroundColor: TacticalTheme.primary,
          foregroundColor: Colors.black,
          minimumSize: const Size(double.infinity, 46),
        ),
        onPressed: onPressed,
        child: Text(label, style: const TextStyle(fontWeight: FontWeight.bold)),
      ),
    );

// ---------------------------------------------------------------------------
// Triage (START / JumpSTART) — PS-005, PS-029
// ---------------------------------------------------------------------------

/// Returns {'triage_category','protocol','rationale','inputs'} or null if cancelled.
Future<Map<String, dynamic>?> showTriageForm(BuildContext context, {bool pediatricDefault = false}) =>
    _sheet(context, TriageForm(pediatricDefault: pediatricDefault));

class TriageForm extends StatefulWidget {
  final bool pediatricDefault;
  const TriageForm({super.key, this.pediatricDefault = false});
  @override
  State<TriageForm> createState() => _TriageFormState();
}

class _TriageFormState extends State<TriageForm> {
  late bool pediatric = widget.pediatricDefault;
  bool canWalk = false;
  bool breathing = true;
  bool airwayRepositioned = false;
  bool? apneicPulse; // JumpSTART only
  bool rescueBreaths = false; // JumpSTART only
  bool pulse = true;
  bool followsCommands = true; // START
  String avpu = 'A'; // JumpSTART
  final rr = TextEditingController();
  final crt = TextEditingController();
  List<String> errors = [];

  @override
  void dispose() {
    rr.dispose();
    crt.dispose();
    super.dispose();
  }

  Widget _switch(String label, bool v, ValueChanged<bool> on, {Key? key}) => SwitchListTile(
        key: key,
        contentPadding: EdgeInsets.zero,
        title: Text(label, style: const TextStyle(color: Colors.white, fontSize: 13)),
        value: v,
        onChanged: (x) => setState(() => on(x)),
      );

  void _submitForm() {
    final e = StartTriageEngine.validateInputs(
      pediatric: pediatric,
      canWalk: canWalk,
      breathing: breathing,
      respirationRateText: rr.text,
      capillaryRefillText: pediatric ? '' : crt.text,
    );
    if (!pediatric && !canWalk && !breathing) {
      // airway question is shown; no extra validation needed
    }
    if (pediatric && !canWalk && !breathing && !airwayRepositioned && apneicPulse == null) {
      e.add('Record whether a peripheral pulse is palpable.');
    }
    setState(() => errors = e);
    if (e.isNotEmpty) return;

    final rate = int.tryParse(rr.text.trim());
    final crtV = double.tryParse(crt.text.trim());
    final result = pediatric
        ? StartTriageEngine.evaluateJumpStart(
            canWalk: canWalk,
            breathing: breathing,
            breathingAfterAirwayPositioning: airwayRepositioned,
            peripheralPulseWhenApneic: apneicPulse,
            breathingAfterRescueBreaths: rescueBreaths,
            respirationRate: rate,
            peripheralPulsePresent: pulse,
            avpu: avpu,
          )
        : StartTriageEngine.evaluateStart(
            canWalk: canWalk,
            breathing: breathing,
            airwayRepositionedBreathing: airwayRepositioned,
            respirationRate: rate,
            radialPulsePresent: pulse,
            capillaryRefillSeconds: crtV,
            followsSimpleCommands: followsCommands,
          );
    Navigator.pop(context, {
      'triage_category': result['category'],
      'protocol': result['protocol'],
      'rationale': result['rationale'],
      'inputs': {
        'pediatric': pediatric,
        'can_walk': canWalk,
        'breathing': breathing,
        if (!breathing) 'breathing_after_airway_positioning': airwayRepositioned,
        if (pediatric && !breathing && !airwayRepositioned) 'peripheral_pulse_when_apneic': apneicPulse,
        if (pediatric && !breathing && !airwayRepositioned && apneicPulse == true) 'breathing_after_rescue_breaths': rescueBreaths,
        if (rate != null) 'respiratory_rate': rate,
        if (breathing) (pediatric ? 'peripheral_pulse' : 'radial_pulse'): pulse,
        if (!pediatric && crtV != null) 'capillary_refill_s': crtV,
        if (!pediatric && breathing) 'follows_commands': followsCommands,
        if (pediatric && breathing) 'avpu': avpu,
      },
    });
  }

  @override
  Widget build(BuildContext context) {
    final showLater = !canWalk && breathing;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      _title(pediatric ? 'JumpSTART TRIAGE (child ~1–8 y)' : 'START TRIAGE (adult)'),
      SegmentedButton<bool>(
        segments: const [
          ButtonSegment(value: false, label: Text('Adult (START)')),
          ButtonSegment(value: true, label: Text('Child (JumpSTART)')),
        ],
        selected: {pediatric},
        onSelectionChanged: (s) => setState(() => pediatric = s.first),
      ),
      const SizedBox(height: 8),
      _switch('Able to walk?', canWalk, (v) => canWalk = v, key: const Key('triage_walk')),
      if (!canWalk) _switch('Breathing spontaneously?', breathing, (v) => breathing = v, key: const Key('triage_breathing')),
      if (!canWalk && !breathing)
        _switch('Breathes after airway repositioning?', airwayRepositioned, (v) => airwayRepositioned = v,
            key: const Key('triage_airway')),
      if (pediatric && !canWalk && !breathing && !airwayRepositioned) ...[
        const Text('Palpable peripheral pulse?', style: TextStyle(color: Colors.white, fontSize: 13)),
        Row(children: [
          ChoiceChip(label: const Text('Yes'), selected: apneicPulse == true, onSelected: (_) => setState(() => apneicPulse = true)),
          const SizedBox(width: 8),
          ChoiceChip(label: const Text('No'), selected: apneicPulse == false, onSelected: (_) => setState(() => apneicPulse = false)),
        ]),
        if (apneicPulse == true)
          _switch('Breathes after 5 rescue breaths?', rescueBreaths, (v) => rescueBreaths = v),
      ],
      if (showLater) ...[
        TextField(
          key: const Key('triage_rr'),
          controller: rr,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
            labelText: 'Respiratory rate (breaths/min) *',
            helperText: pediatric ? 'RED if < 15 or > 45' : 'RED if > 30 or < 10',
          ),
        ),
        _switch(pediatric ? 'Palpable peripheral pulse?' : 'Radial pulse present?', pulse, (v) => pulse = v,
            key: const Key('triage_pulse')),
        if (!pediatric)
          TextField(
            key: const Key('triage_crt'),
            controller: crt,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(labelText: 'Capillary refill (s), optional', helperText: 'RED if > 2 s'),
          ),
        if (!pediatric)
          _switch('Follows simple commands?', followsCommands, (v) => followsCommands = v, key: const Key('triage_commands')),
        if (pediatric) ...[
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            initialValue: avpu,
            decoration: const InputDecoration(labelText: 'AVPU'),
            items: const [
              DropdownMenuItem(value: 'A', child: Text('A – Alert')),
              DropdownMenuItem(value: 'V', child: Text('V – responds to Voice')),
              DropdownMenuItem(value: 'P_APPROPRIATE', child: Text('P – appropriate response to Pain')),
              DropdownMenuItem(value: 'P_INAPPROPRIATE', child: Text('P – inappropriate (posturing)')),
              DropdownMenuItem(value: 'U', child: Text('U – Unresponsive')),
            ],
            onChanged: (v) => setState(() => avpu = v ?? 'A'),
          ),
        ],
      ],
      _errors(errors),
      _submit('CALCULATE & COMMIT TRIAGE', _submitForm, key: const Key('triage_submit')),
      const Padding(
        padding: EdgeInsets.only(top: 8),
        child: Text('Decision support only — the responder remains responsible for the category.',
            style: TextStyle(color: TacticalTheme.textMuted, fontSize: 11)),
      ),
    ]);
  }
}

// ---------------------------------------------------------------------------
// Vitals — PS-017
// ---------------------------------------------------------------------------

class _NumField {
  final String key;
  final String label;
  final num min;
  final num max;
  final bool decimal;
  const _NumField(this.key, this.label, this.min, this.max, {this.decimal = false});
}

const _vitalFields = [
  _NumField('respiratory_rate', 'Resp. rate (/min)', 0, 80),
  _NumField('heart_rate', 'Heart rate (/min)', 0, 250),
  _NumField('spo2_percent', 'SpO₂ (%)', 50, 100),
  _NumField('systolic_bp', 'Systolic BP (mmHg)', 40, 300),
  _NumField('diastolic_bp', 'Diastolic BP (mmHg)', 20, 200),
  _NumField('temperature_c', 'Temperature (°C)', 25, 45, decimal: true),
  _NumField('gcs', 'GCS (3–15)', 3, 15),
];

/// Validates raw vitals text. Returns (payload, errors).
(Map<String, dynamic>, List<String>) validateVitals(Map<String, String> raw, {String? avpu}) {
  final payload = <String, dynamic>{};
  final errors = <String>[];
  for (final f in _vitalFields) {
    final t = (raw[f.key] ?? '').trim();
    if (t.isEmpty) continue;
    final v = f.decimal ? double.tryParse(t) : int.tryParse(t);
    if (v == null) {
      errors.add('${f.label}: not a ${f.decimal ? 'number' : 'whole number'}');
    } else if (v < f.min || v > f.max) {
      errors.add('${f.label}: $v is outside ${f.min}–${f.max}');
    } else {
      payload[f.key] = v;
    }
  }
  if (payload['systolic_bp'] != null &&
      payload['diastolic_bp'] != null &&
      (payload['diastolic_bp'] as num) >= (payload['systolic_bp'] as num)) {
    errors.add('Diastolic BP must be lower than systolic BP');
  }
  if (avpu != null) payload['avpu'] = avpu;
  if (payload.isEmpty && errors.isEmpty) errors.add('Enter at least one vital sign');
  return (payload, errors);
}

Future<Map<String, dynamic>?> showVitalsForm(BuildContext context) => _sheet(context, const VitalsForm());

class VitalsForm extends StatefulWidget {
  const VitalsForm({super.key});
  @override
  State<VitalsForm> createState() => _VitalsFormState();
}

class _VitalsFormState extends State<VitalsForm> {
  final Map<String, TextEditingController> c = {for (final f in _vitalFields) f.key: TextEditingController()};
  String? avpu;
  List<String> errors = [];

  @override
  void dispose() {
    for (final x in c.values) {
      x.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      _title('RECORD VITAL SIGNS'),
      Wrap(spacing: 12, runSpacing: 4, children: [
        for (final f in _vitalFields)
          SizedBox(
            width: 150,
            child: TextField(
              key: Key('vital_${f.key}'),
              controller: c[f.key],
              keyboardType: TextInputType.numberWithOptions(decimal: f.decimal),
              decoration: InputDecoration(labelText: f.label),
            ),
          ),
      ]),
      const SizedBox(height: 8),
      DropdownButtonFormField<String?>(
        initialValue: avpu,
        decoration: const InputDecoration(labelText: 'AVPU (optional)'),
        items: const [
          DropdownMenuItem(value: null, child: Text('—')),
          DropdownMenuItem(value: 'A', child: Text('A')),
          DropdownMenuItem(value: 'V', child: Text('V')),
          DropdownMenuItem(value: 'P', child: Text('P')),
          DropdownMenuItem(value: 'U', child: Text('U')),
        ],
        onChanged: (v) => setState(() => avpu = v),
      ),
      _errors(errors),
      _submit('SAVE VITALS', () {
        final (payload, e) = validateVitals({for (final k in c.keys) k: c[k]!.text}, avpu: avpu);
        setState(() => errors = e);
        if (e.isEmpty) Navigator.pop(context, payload);
      }, key: const Key('vitals_submit')),
    ]);
  }
}

// ---------------------------------------------------------------------------
// Observation with real speech input — PS-003, PS-009, PS-032
// ---------------------------------------------------------------------------

Future<Map<String, dynamic>?> showObservationForm(BuildContext context) => _sheet(context, const ObservationForm());

class ObservationForm extends StatefulWidget {
  const ObservationForm({super.key});
  @override
  State<ObservationForm> createState() => _ObservationFormState();
}

class _ObservationFormState extends State<ObservationForm> {
  final text = TextEditingController();
  bool listening = false;
  bool usedSpeech = false;
  double? confidence;
  String? speechStatus;
  String? error;
  VoiceExtraction extraction = const VoiceExtraction();
  bool saveExtracted = true;

  @override
  void initState() {
    super.initState();
    text.addListener(_reExtract);
  }

  void _reExtract() {
    final e = ClinicalVoiceExtractor.extract(text.text);
    if (e.summary().join('|') != extraction.summary().join('|')) setState(() => extraction = e);
  }

  @override
  void dispose() {
    SpeechInputService().stop();
    text.dispose();
    super.dispose();
  }

  Future<void> _toggleSpeech() async {
    if (listening) {
      await SpeechInputService().stop();
      setState(() => listening = false);
      return;
    }
    final avail = await SpeechInputService().initialize();
    if (!mounted) return;
    if (avail != SpeechAvailability.available) {
      setState(() => speechStatus = switch (avail) {
            SpeechAvailability.permissionDenied => 'Microphone permission denied.',
            SpeechAvailability.notSupported => 'Speech recognition is not available on this device.',
            _ => 'Speech recognition failed to start.',
          });
      return;
    }
    final prefix = text.text.trim();
    setState(() {
      listening = true;
      speechStatus = 'Listening… speak now. Review the text before saving.';
    });
    await SpeechInputService().listen((r) {
      if (!mounted) return;
      setState(() {
        text.text = prefix.isEmpty ? r.text : '$prefix ${r.text}';
        usedSpeech = r.text.isNotEmpty || usedSpeech;
        confidence = r.confidence ?? confidence;
        if (r.isFinal) {
          listening = false;
          speechStatus = 'Recognition finished. Edit if needed.';
        }
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      _title('VOICE NOTE / OBSERVATION'),
      TextField(
        key: const Key('observation_text'),
        controller: text,
        maxLines: 4,
        decoration: const InputDecoration(border: OutlineInputBorder(), hintText: 'Type or dictate the observation'),
      ),
      const SizedBox(height: 8),
      OutlinedButton.icon(
        key: const Key('observation_mic'),
        onPressed: _toggleSpeech,
        icon: Icon(listening ? Icons.stop : Icons.mic),
        label: Text(listening ? 'STOP DICTATION' : 'DICTATE (device speech recognition)'),
      ),
      if (speechStatus != null)
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(speechStatus!, style: const TextStyle(color: TacticalTheme.textSecondary, fontSize: 12)),
        ),
      if (!extraction.isEmpty)
        Container(
          key: const Key('voice_extraction'),
          margin: const EdgeInsets.only(top: 10),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: TacticalTheme.surfaceVariant,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: TacticalTheme.primary.withValues(alpha: 0.5)),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('FOUND IN THE NOTE (on-device, offline)',
                style: TextStyle(color: TacticalTheme.primary, fontSize: 11, fontWeight: FontWeight.bold)),
            const SizedBox(height: 6),
            Wrap(spacing: 6, runSpacing: 4, children: [
              for (final c in extraction.summary())
                Chip(label: Text(c, style: const TextStyle(fontSize: 11)), visualDensity: VisualDensity.compact),
            ]),
            // Own Material so the tile's ink isn't hidden by the coloured panel behind it.
            Material(
              type: MaterialType.transparency,
              child: CheckboxListTile(
                key: const Key('voice_save_extracted'),
                contentPadding: EdgeInsets.zero,
                dense: true,
                value: saveExtracted,
                onChanged: (v) => setState(() => saveExtracted = v ?? false),
                title: const Text('Also save these as vitals / injuries / allergies', style: TextStyle(fontSize: 12)),
                subtitle: const Text('Check them against what you said before saving.', style: TextStyle(fontSize: 11)),
              ),
            ),
          ]),
        ),
      if (error != null) _errors([error!]),
      _submit('SAVE VOICE NOTE', () {
        final t = text.text.trim();
        if (t.isEmpty) {
          setState(() => error = 'Observation text is empty');
          return;
        }
        Navigator.pop(context, {
          'text': t,
          'source': usedSpeech ? 'SPEECH_RECOGNITION_REVIEWED' : 'MANUAL_ENTRY',
          if (usedSpeech && confidence != null) 'speech_confidence': double.parse(confidence!.toStringAsFixed(2)),
          if (saveExtracted && !extraction.isEmpty) '_extraction': extraction,
        });
      }, key: const Key('observation_submit')),
    ]);
  }
}

// ---------------------------------------------------------------------------
// Simple single-purpose forms
// ---------------------------------------------------------------------------

Future<Map<String, dynamic>?> showAllergyForm(BuildContext context) => _sheet(
      context,
      _TextFieldsForm(
        title: 'DOCUMENT ALLERGY',
        fields: const [('allergy', 'Allergen (drug / class / substance) *', true), ('reaction', 'Reaction (optional)', false)],
        submitLabel: 'SAVE ALLERGY',
      ),
    );

Future<Map<String, dynamic>?> showInjuryForm(BuildContext context) => _sheet(
      context,
      _TextFieldsForm(
        title: 'RECORD INJURY',
        fields: const [('body_region', 'Body region *', true), ('description', 'Description *', true)],
        submitLabel: 'SAVE INJURY',
      ),
    );

Future<Map<String, dynamic>?> showDetailsForm(BuildContext context, Map<String, dynamic> current) => _sheet(
      context,
      _TextFieldsForm(
        title: 'CASUALTY DETAILS',
        fields: const [
          ('estimated_age', 'Estimated age', false),
          ('sex', 'Sex', false),
          ('description', 'Identifying description (clothing, features)', false),
          ('name', 'Name, if known', false),
        ],
        initial: current.map((k, v) => MapEntry(k, v.toString())),
        submitLabel: 'SAVE DETAILS',
        requireAny: true,
      ),
    );

Future<Map<String, dynamic>?> showMedicationForm(BuildContext context) => _sheet(context, const MedicationForm());

class _TextFieldsForm extends StatefulWidget {
  final String title;
  final List<(String, String, bool)> fields;
  final String submitLabel;
  final Map<String, String> initial;
  final bool requireAny;
  const _TextFieldsForm({
    required this.title,
    required this.fields,
    required this.submitLabel,
    this.initial = const {},
    this.requireAny = false,
  });
  @override
  State<_TextFieldsForm> createState() => _TextFieldsFormState();
}

class _TextFieldsFormState extends State<_TextFieldsForm> {
  late final Map<String, TextEditingController> c = {
    for (final f in widget.fields) f.$1: TextEditingController(text: widget.initial[f.$1] ?? '')
  };
  List<String> errors = [];

  @override
  void dispose() {
    for (final x in c.values) {
      x.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      _title(widget.title),
      for (final f in widget.fields)
        TextField(key: Key('field_${f.$1}'), controller: c[f.$1], decoration: InputDecoration(labelText: f.$2)),
      _errors(errors),
      _submit(widget.submitLabel, () {
        final out = <String, dynamic>{};
        final e = <String>[];
        for (final f in widget.fields) {
          final v = c[f.$1]!.text.trim();
          if (f.$3 && v.isEmpty) e.add('${f.$2.replaceAll(' *', '')} is required');
          if (v.length > 500) e.add('${f.$2} is too long');
          if (v.isNotEmpty) out[f.$1] = v;
        }
        if (widget.requireAny && out.isEmpty) e.add('Enter at least one field');
        setState(() => errors = e);
        if (e.isEmpty) Navigator.pop(context, out);
      }, key: const Key('text_form_submit')),
    ]);
  }
}

class MedicationForm extends StatefulWidget {
  const MedicationForm({super.key});
  @override
  State<MedicationForm> createState() => _MedicationFormState();
}

class _MedicationFormState extends State<MedicationForm> {
  final drug = TextEditingController();
  final dose = TextEditingController();
  String route = 'IV';
  List<String> errors = [];

  @override
  void dispose() {
    drug.dispose();
    dose.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      _title('RECORD MEDICATION GIVEN'),
      TextField(key: const Key('med_drug'), controller: drug, decoration: const InputDecoration(labelText: 'Drug *')),
      TextField(
        key: const Key('med_dose'),
        controller: dose,
        decoration: const InputDecoration(labelText: 'Dose with unit * (e.g. 5 mg)'),
      ),
      DropdownButtonFormField<String>(
        initialValue: route,
        decoration: const InputDecoration(labelText: 'Route'),
        items: ['IV', 'IM', 'IO', 'PO', 'SC', 'IN', 'Inhaled', 'Topical']
            .map((r) => DropdownMenuItem(value: r, child: Text(r)))
            .toList(),
        onChanged: (v) => setState(() => route = v ?? 'IV'),
      ),
      _errors(errors),
      _submit('CONTINUE', () {
        final e = <String>[];
        if (drug.text.trim().isEmpty) e.add('Drug is required');
        if (!RegExp(r'^\s*\d+(\.\d+)?\s*(mg|mcg|µg|g|ml|mL|IU|units?|mmol|%)\s*$', caseSensitive: false)
            .hasMatch(dose.text)) {
          e.add('Dose must be a number with a unit (mg, mcg, g, mL, IU, units, mmol, %)');
        }
        setState(() => errors = e);
        if (e.isEmpty) {
          Navigator.pop(context, {'drug_name': drug.text.trim(), 'dosage': dose.text.trim(), 'route': route});
        }
      }, key: const Key('med_submit')),
    ]);
  }
}
