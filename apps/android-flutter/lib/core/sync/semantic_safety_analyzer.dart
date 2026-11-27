import '../clinical/allergy_checker.dart';
import '../clinical/patient_projection.dart';
import '../protocol/event_model.dart';

class SemanticDivergence {
  final String conflictType; // 'DIV_TRIAGE_DELTA' | 'DIV_DRUG_ALLERGY'
  final String severity; // 'CRITICAL' | 'WARNING'
  final String description;
  final Map<String, dynamic> metadata;

  const SemanticDivergence({
    required this.conflictType,
    required this.severity,
    required this.description,
    required this.metadata,
  });
}

class SemanticSafetyAnalyzer {
  /// Compares the patient projection before and after an incoming event.
  ///
  /// PS-027: a triage divergence is reported only when the incoming assessment is *concurrent*
  /// with a disagreeing one (the projection's causal frontier ends up with several categories).
  /// A causally later reassessment is an ordinary update, not a conflict.
  static SemanticDivergence? analyzeEvents({
    required List<PeerScribeEvent> existingPatientEvents,
    required PeerScribeEvent incomingEvent,
  }) {
    final before = ProjectedPatient.project(existingPatientEvents);
    if (before == null) return null;

    if (incomingEvent.eventType == 'TRIAGE_STATUS_CHANGED') {
      final after = ProjectedPatient.project([...existingPatientEvents, incomingEvent])!;
      final newlyConflicting = after.hasConflict &&
          (!before.hasConflict || after.divergentCategories.length > before.divergentCategories.length);
      if (newlyConflicting) {
        final cats = after.divergentCategories;
        final severe = cats.contains('RED') && cats.contains('GREEN');
        return SemanticDivergence(
          conflictType: 'DIV_TRIAGE_DELTA',
          severity: severe ? 'CRITICAL' : 'WARNING',
          description: 'Concurrent triage assessments disagree: ${cats.join(" vs ")}.',
          metadata: {
            'categories': cats,
            'incoming_triage': incomingEvent.payload['triage_category'],
            'incoming_actor': incomingEvent.actorId,
            'conflicting_event_ids': after.divergenceFlags.isNotEmpty
                ? after.divergenceFlags.first['conflicting_event_ids']
                : <String>[],
          },
        );
      }
    }

    if (incomingEvent.eventType == 'MEDICATION_RECORDED') {
      final drug = incomingEvent.payload['drug_name']?.toString() ?? '';
      final conflict = AllergyChecker.check(drug, before.knownAllergies);
      if (conflict != null) {
        return SemanticDivergence(
          conflictType: 'DIV_DRUG_ALLERGY',
          severity: 'CRITICAL',
          description: 'CRITICAL WARNING: ${conflict.reason}',
          metadata: {
            'drug_name': drug,
            'allergy': conflict.allergy,
            'administered_by': incomingEvent.actorId,
          },
        );
      }
    }
    return null;
  }

  /// Backwards-compatible entry point (kept for callers holding only a projection).
  static SemanticDivergence? analyze({
    required ProjectedPatient currentPatient,
    required PeerScribeEvent incomingEvent,
  }) {
    if (incomingEvent.eventType == 'MEDICATION_RECORDED') {
      final drug = incomingEvent.payload['drug_name']?.toString() ?? '';
      final conflict = AllergyChecker.check(drug, currentPatient.knownAllergies);
      if (conflict != null) {
        return SemanticDivergence(
          conflictType: 'DIV_DRUG_ALLERGY',
          severity: 'CRITICAL',
          description: 'CRITICAL WARNING: ${conflict.reason}',
          metadata: {'drug_name': drug, 'allergy': conflict.allergy, 'administered_by': incomingEvent.actorId},
        );
      }
    }
    return null;
  }
}
