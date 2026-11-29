/// On-device clinical extraction from a voice note / typed note (edge, offline, rule-based).
///
/// It only reports values that literally appear in the text (spoken number words are
/// converted to digits). Nothing is inferred or invented; the responder reviews every value
/// before it is saved. Ported from the rules in packages/core-engine/src/ai/clinical_extractor.ts
/// and extended with vitals. Research prototype: not a validated clinical NLP system.
class VoiceExtraction {
  final int? respiratoryRate;
  final int? heartRate;
  final int? systolicBp;
  final int? diastolicBp;
  final int? spo2;
  final double? temperatureC;
  final int? gcs;
  final String? avpu; // A V P U
  final bool? canWalk;
  final bool? breathing;
  final bool? radialPulsePresent;
  final List<String> injuries;
  final List<String> allergies;

  const VoiceExtraction({
    this.respiratoryRate,
    this.heartRate,
    this.systolicBp,
    this.diastolicBp,
    this.spo2,
    this.temperatureC,
    this.gcs,
    this.avpu,
    this.canWalk,
    this.breathing,
    this.radialPulsePresent,
    this.injuries = const [],
    this.allergies = const [],
  });

  bool get hasVitals =>
      respiratoryRate != null || heartRate != null || systolicBp != null || spo2 != null || temperatureC != null || gcs != null || avpu != null;

  bool get isEmpty =>
      !hasVitals && canWalk == null && breathing == null && radialPulsePresent == null && injuries.isEmpty && allergies.isEmpty;

  /// Payload for a VITALS_RECORDED event (raw text form, validated by the vitals form rules).
  Map<String, String> vitalsAsText() => {
        if (respiratoryRate != null) 'respiratory_rate': '$respiratoryRate',
        if (heartRate != null) 'heart_rate': '$heartRate',
        if (spo2 != null) 'spo2_percent': '$spo2',
        if (systolicBp != null) 'systolic_bp': '$systolicBp',
        if (diastolicBp != null) 'diastolic_bp': '$diastolicBp',
        if (temperatureC != null) 'temperature_c': temperatureC!.toStringAsFixed(1),
        if (gcs != null) 'gcs': '$gcs',
      };

  /// Human-readable chips for the review panel.
  List<String> summary() => [
        if (respiratoryRate != null) 'RR $respiratoryRate',
        if (heartRate != null) 'Pulse $heartRate',
        if (systolicBp != null) 'BP $systolicBp/${diastolicBp ?? '?'}',
        if (spo2 != null) 'SpO₂ $spo2%',
        if (temperatureC != null) 'Temp ${temperatureC!.toStringAsFixed(1)} °C',
        if (gcs != null) 'GCS $gcs',
        if (avpu != null) 'AVPU $avpu',
        if (canWalk == true) 'Walking',
        if (canWalk == false) 'Cannot walk',
        if (breathing == false) 'Not breathing',
        if (radialPulsePresent == false) 'No radial pulse',
        ...injuries.map((i) => 'Injury: $i'),
        ...allergies.map((a) => 'Allergy: $a'),
      ];
}

class ClinicalVoiceExtractor {
  static const Map<String, int> _units = {
    'zero': 0, 'one': 1, 'two': 2, 'three': 3, 'four': 4, 'five': 5, 'six': 6, 'seven': 7, 'eight': 8, 'nine': 9,
    'ten': 10, 'eleven': 11, 'twelve': 12, 'thirteen': 13, 'fourteen': 14, 'fifteen': 15, 'sixteen': 16,
    'seventeen': 17, 'eighteen': 18, 'nineteen': 19,
  };
  static const Map<String, int> _tens = {
    'twenty': 20, 'thirty': 30, 'forty': 40, 'fifty': 50, 'sixty': 60, 'seventy': 70, 'eighty': 80, 'ninety': 90,
  };

  /// "one hundred twenty", "ninety eight", "thirty-two" -> digits.
  static String normalizeNumbers(String input) {
    var t = input.toLowerCase().replaceAll('-', ' ');
    final word = '(?:${[..._units.keys, ..._tens.keys, 'hundred', 'and'].join('|')})';
    t = t.replaceAllMapped(RegExp('\\b$word(?:\\s+$word)*\\b'), (m) {
      final parts = m.group(0)!.split(RegExp(r'\s+')).where((w) => w != 'and').toList();
      if (parts.isEmpty) return m.group(0)!;
      var total = 0, current = 0;
      var used = false;
      for (final w in parts) {
        if (_units.containsKey(w)) {
          current += _units[w]!;
          used = true;
        } else if (_tens.containsKey(w)) {
          current += _tens[w]!;
          used = true;
        } else if (w == 'hundred') {
          current = (current == 0 ? 1 : current) * 100;
          used = true;
        }
      }
      total += current;
      return used ? '$total' : m.group(0)!;
    });
    return t;
  }

  static int? _int(RegExp re, String t, {int group = 1, int min = 0, int max = 999}) {
    final m = re.firstMatch(t);
    if (m == null) return null;
    final v = int.tryParse(m.group(group)!);
    if (v == null || v < min || v > max) return null;
    return v;
  }

  static const List<String> _injuryWords = [
    'fracture', 'broken', 'laceration', 'cut', 'burn', 'burns', 'bleeding', 'haemorrhage', 'hemorrhage', 'wound',
    'amputation', 'crush', 'dislocation', 'head injury', 'puncture', 'gunshot', 'stab', 'contusion', 'bruise',
    'swelling', 'deformity', 'abrasion',
  ];

  static VoiceExtraction extract(String raw) {
    final t = normalizeNumbers(raw).replaceAll(RegExp(r"['’]"), '');

    final rr = _int(RegExp(r'\b(?:rr|resp(?:iratory)?(?:\s+rate)?|respirations?|breathing\s+rate)\D{0,15}?(\d{1,3})\b(?!\s*(?:/|over)\s*\d)'), t, min: 0, max: 80) ??
        _int(RegExp(r'\b(\d{1,3})\s*(?:breaths|breath)\b'), t, min: 0, max: 80);
    final hr = _int(RegExp(r'\b(?:pulse(?:\s+rate)?|heart\s*rate|hr)\D{0,12}?(\d{2,3})\b(?!\s*(?:/|over)\s*\d)'), t, min: 20, max: 250) ??
        _int(RegExp(r'\b(\d{2,3})\s*(?:bpm|beats)\b'), t, min: 20, max: 250);
    final bp = RegExp(r'\b(\d{2,3})\s*(?:/|over)\s*(\d{2,3})\b').firstMatch(t);
    int? sys, dia;
    if (bp != null) {
      sys = int.tryParse(bp.group(1)!);
      dia = int.tryParse(bp.group(2)!);
      if (sys == null || dia == null || sys < 40 || sys > 300 || dia < 20 || dia > 200 || dia >= sys) {
        sys = null;
        dia = null;
      }
    }
    final spo2 = _int(RegExp(r'\b(?:spo2|sp\s*o\s*2|sats?|saturation|oxygen(?:\s+saturation)?)\D{0,12}?(\d{2,3})\b'), t, min: 50, max: 100);
    double? temp;
    final tm = RegExp(r'\b(?:temp(?:erature)?)\D{0,10}?(\d{2,3}(?:\.\d)?)\b').firstMatch(t);
    if (tm != null) {
      final v = double.tryParse(tm.group(1)!);
      if (v != null) {
        if (v >= 25 && v <= 45) temp = v;
        if (v >= 77 && v <= 113) temp = double.parse(((v - 32) * 5 / 9).toStringAsFixed(1)); // spoken in °F
      }
    }
    final gcs = _int(RegExp(r'\b(?:gcs|glasgow(?:\s+coma\s+scale)?)\D{0,10}?(\d{1,2})\b'), t, min: 3, max: 15);

    bool? canWalk;
    if (RegExp(r'\b(?:cannot|cant|unable to|not)\s+(?:walk|stand)').hasMatch(t) || t.contains('immobile')) {
      canWalk = false;
    } else if (RegExp(r'\b(?:walking|ambulatory|can walk|able to walk|walking wounded)\b').hasMatch(t)) {
      canWalk = true;
    }

    bool? breathing;
    if (RegExp(r'\b(?:not breathing|no breathing|stopped breathing|apnoeic|apneic|no respirations?)\b').hasMatch(t)) {
      breathing = false;
    } else if (rr != null && rr > 0) {
      breathing = true;
    }

    bool? radial;
    if (RegExp(r'\b(?:no|absent|without)\s+radial(?:\s+pulse)?\b|\bradial(?:\s+pulse)?\s+(?:absent|not present|not palpable)').hasMatch(t)) {
      radial = false;
    } else if (RegExp(r'\bradial(?:\s+pulse)?\s+(?:present|palpable|strong|weak)\b|\b(?:weak|strong|palpable|present)\s+radial\b').hasMatch(t)) {
      radial = true;
    }

    String? avpu;
    if (RegExp(r'\b(?:unresponsive|unconscious)\b').hasMatch(t)) {
      avpu = 'U';
    } else if (RegExp(r'\bresponds? (?:only )?to pain\b').hasMatch(t)) {
      avpu = 'P';
    } else if (RegExp(r'\bresponds? (?:only )?to (?:voice|verbal)').hasMatch(t)) {
      avpu = 'V';
    } else if (RegExp(r'\b(?:alert|awake and oriented|fully conscious)\b').hasMatch(t)) {
      avpu = 'A';
    }

    // Injuries: the clause around each injury keyword ("open fracture left femur").
    final injuries = <String>[];
    for (final clause in raw.split(RegExp(r'[,.;\n]|\band\b', caseSensitive: false))) {
      final c = clause.trim();
      final lc = c.toLowerCase();
      if (c.isEmpty || c.length > 120) continue;
      if (lc.contains('allerg')) continue;
      if (_injuryWords.any((w) => RegExp('\\b$w\\b').hasMatch(lc))) {
        if (!injuries.contains(c)) injuries.add(c);
      }
    }

    final allergies = <String>[
      for (final m in RegExp(r'\ballergic to ([a-z][a-z\- ]{2,30}?)(?=[,.;]|\band\b|$)', caseSensitive: false).allMatches(raw))
        m.group(1)!.trim(),
      for (final m in RegExp(r'\ballergy to ([a-z][a-z\- ]{2,30}?)(?=[,.;]|\band\b|$)', caseSensitive: false).allMatches(raw))
        m.group(1)!.trim(),
    ];

    return VoiceExtraction(
      respiratoryRate: rr,
      heartRate: hr,
      systolicBp: sys,
      diastolicBp: dia,
      spo2: spo2,
      temperatureC: temp,
      gcs: gcs,
      avpu: avpu,
      canWalk: canWalk,
      breathing: breathing,
      radialPulsePresent: radial,
      injuries: injuries,
      allergies: allergies.toSet().toList(),
    );
  }
}
