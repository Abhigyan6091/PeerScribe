/// Mass-casualty triage engines (research prototype — NOT a certified medical device).
///
/// Sources (algorithm structure only; thresholds as published):
///  * START: Benson M, Koenig KL, Schultz CH. Disaster triage: START, then SAVE.
///    Prehosp Disaster Med 1996;11(2):117-124, and the U.S. HHS CHEMM START algorithm chart.
///    This engine also treats RR < 10 as IMMEDIATE (a common modification, matching
///    packages/core-engine/src/clinical/start_triage.ts).
///  * JumpSTART (children ~1-8 years): Romig LE. Pediatric triage. A system to JumpSTART your
///    triage of young patients at MCIs. JEMS 2002;27(7):52-58, and the CHEMM JumpSTART chart.
///
/// The logic must be reviewed by a qualified clinician before any operational use.
class StartTriageEngine {
  static const String categoryRed = 'RED';
  static const String categoryYellow = 'YELLOW';
  static const String categoryGreen = 'GREEN';
  static const String categoryBlack = 'BLACK';

  static const String protocolStart = 'START_ADULT_v1.0';
  static const String protocolJumpStart = 'JUMPSTART_PEDIATRIC_v1.0';

  static Map<String, dynamic> _r(String cat, String protocol, String rationale) =>
      {'category': cat, 'protocol': protocol, 'rationale': rationale};

  /// Adult START.
  static Map<String, dynamic> evaluateStart({
    required bool canWalk,
    required bool breathing,
    bool airwayRepositionedBreathing = false,
    int? respirationRate,
    bool radialPulsePresent = true,
    double? capillaryRefillSeconds,
    bool followsSimpleCommands = true,
  }) {
    const p = protocolStart;
    if (canWalk) return _r(categoryGreen, p, 'Patient is ambulatory (walking wounded).');

    if (!breathing) {
      return airwayRepositionedBreathing
          ? _r(categoryRed, p, 'Breathing restored only upon airway repositioning.')
          : _r(categoryBlack, p, 'Apneic after airway positioning (Expectant/Deceased).');
    }

    if (respirationRate != null && (respirationRate > 30 || respirationRate < 10)) {
      return _r(categoryRed, p, 'Severe respiratory compromise (Rate: $respirationRate/min).');
    }

    if (!radialPulsePresent || (capillaryRefillSeconds != null && capillaryRefillSeconds > 2.0)) {
      return _r(categoryRed, p, 'Impaired perfusion: absent radial pulse or CRT > 2s.');
    }

    if (!followsSimpleCommands) {
      return _r(categoryRed, p, 'Altered mental status: unable to follow simple commands.');
    }

    return _r(categoryYellow, p, 'Non-ambulatory but hemodynamically stable. Delayed evacuation.');
  }

  /// Paediatric JumpSTART. [avpu] is one of A, V, P_APPROPRIATE, P_INAPPROPRIATE, U.
  static Map<String, dynamic> evaluateJumpStart({
    required bool canWalk,
    required bool breathing,
    bool breathingAfterAirwayPositioning = false,
    bool? peripheralPulseWhenApneic,
    bool breathingAfterRescueBreaths = false,
    int? respirationRate,
    bool peripheralPulsePresent = true,
    String avpu = 'A',
  }) {
    const p = protocolJumpStart;
    if (canWalk) return _r(categoryGreen, p, 'Child is ambulatory (minor). Re-assess secondarily.');

    if (!breathing) {
      if (breathingAfterAirwayPositioning) {
        return _r(categoryRed, p, 'Spontaneous breathing after airway positioning.');
      }
      if (peripheralPulseWhenApneic != true) {
        return _r(categoryBlack, p, 'Apneic with no palpable peripheral pulse.');
      }
      return breathingAfterRescueBreaths
          ? _r(categoryRed, p, 'Breathing resumed after 5 rescue breaths.')
          : _r(categoryBlack, p, 'Apneic after airway positioning and 5 rescue breaths.');
    }

    if (respirationRate != null && (respirationRate < 15 || respirationRate > 45)) {
      return _r(categoryRed, p, 'Respiratory rate $respirationRate/min outside 15-45.');
    }

    if (!peripheralPulsePresent) {
      return _r(categoryRed, p, 'No palpable peripheral pulse.');
    }

    if (avpu == 'P_INAPPROPRIATE' || avpu == 'U') {
      return _r(categoryRed, p, 'AVPU: inappropriate response to pain or unresponsive.');
    }

    return _r(categoryYellow, p, 'Non-ambulatory; breathing, perfusion and mental status within JumpSTART limits.');
  }

  /// Returns validation errors for triage form inputs (empty list = valid).
  static List<String> validateInputs({
    required bool pediatric,
    required bool canWalk,
    required bool breathing,
    String? respirationRateText,
    String? capillaryRefillText,
  }) {
    final errors = <String>[];
    if (!canWalk && breathing) {
      final rr = int.tryParse((respirationRateText ?? '').trim());
      if (rr == null) {
        errors.add('Respiratory rate (breaths/min) is required for a breathing, non-ambulatory patient.');
      } else if (rr < 1 || rr > (pediatric ? 120 : 80)) {
        errors.add('Respiratory rate $rr is outside the plausible range.');
      }
    }
    final crt = (capillaryRefillText ?? '').trim();
    if (crt.isNotEmpty) {
      final v = double.tryParse(crt);
      if (v == null || v < 0 || v > 15) errors.add('Capillary refill must be a number of seconds (0-15).');
    }
    return errors;
  }
}
