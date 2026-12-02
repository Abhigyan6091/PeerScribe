import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../protocol/event_model.dart';

/// Triage-setting events: assessments and human resolutions of conflicting assessments.
const Set<String> _assessmentTypes = {'TRIAGE_STATUS_CHANGED', 'DIVERGENCE_RESOLVED'};

String? _assessmentCategory(PeerScribeEvent e) {
  if (e.eventType == 'TRIAGE_STATUS_CHANGED') return e.payload['triage_category']?.toString();
  if (e.eventType == 'DIVERGENCE_RESOLVED') return e.payload['resolved_category']?.toString();
  return null;
}

/// True if [a] causally precedes [b], i.e. the author of [b] had already seen [a].
///
/// - Same author: a lower actor_sequence precedes a higher one.
/// - Different authors: [b].causal_context records the highest sequence of [a]'s author that
///   [b]'s device had stored when [b] was created.
/// - Legacy resolution events written before causal contexts existed (empty context) are taken
///   to supersede every assessment with a lower Lamport time, as v1.1 intended.
bool happenedBefore(PeerScribeEvent a, PeerScribeEvent b) {
  if (a.eventId == b.eventId) return false;
  if (a.actorId == b.actorId) return a.actorSequence < b.actorSequence;
  final seen = b.causalContext[a.actorId];
  if (seen != null) return seen >= a.actorSequence;
  if (b.causalContext.isEmpty && b.eventType == 'DIVERGENCE_RESOLVED') {
    return a.lamportTimestamp < b.lamportTimestamp;
  }
  final ids = b.payload['supersedes_event_ids'];
  if (ids is List && ids.contains(a.eventId)) return true;
  return false;
}

class ProjectedPatient {
  final String patientId;
  final String operationId;
  final String ephemeralId;
  /// Node that created the casualty record, and the id of that PATIENT_CREATED event.
  final String createdBy;
  final String creationEventId;
  String activeTriage; // RED | YELLOW | GREEN | BLACK | UNASSESSED | CONFLICT
  String triageDisplayLabel;
  String divergenceState; // 'NONE' | 'DETECTED' | 'ACKNOWLEDGED' | 'RESOLVED'
  List<String> divergentCategories;
  final String createdAtUtc;
  String updatedAtUtc;
  final Map<String, int> vectorClock;
  final List<Map<String, dynamic>> triageHistory;
  final List<Map<String, dynamic>> vitals;
  final List<Map<String, dynamic>> injuries;
  final List<Map<String, dynamic>> medications;
  final List<String> knownAllergies;
  final List<Map<String, dynamic>> notes;
  final List<Map<String, dynamic>> photos;
  final List<Map<String, dynamic>> locations;
  final List<Map<String, dynamic>> divergenceFlags;
  final List<Map<String, dynamic>> authorizationFailures;
  final Map<String, dynamic> details;
  String? sectorGeohash;

  ProjectedPatient({
    required this.patientId,
    required this.operationId,
    required this.ephemeralId,
    this.createdBy = '',
    this.creationEventId = '',
    this.activeTriage = 'UNASSESSED',
    this.triageDisplayLabel = 'UNASSESSED',
    this.divergenceState = 'NONE',
    List<String>? divergentCategories,
    required this.createdAtUtc,
    required this.updatedAtUtc,
    required this.vectorClock,
    required this.triageHistory,
    required this.vitals,
    required this.injuries,
    required this.medications,
    required this.knownAllergies,
    required this.notes,
    List<Map<String, dynamic>>? photos,
    List<Map<String, dynamic>>? locations,
    required this.divergenceFlags,
    List<Map<String, dynamic>>? authorizationFailures,
    Map<String, dynamic>? details,
    this.sectorGeohash,
  })  : divergentCategories = divergentCategories ?? [],
        photos = photos ?? [],
        locations = locations ?? [],
        authorizationFailures = authorizationFailures ?? [],
        details = details ?? {};

  bool get hasConflict => activeTriage == 'CONFLICT';

  /// User-editable title (rename); falls back to the casualty tag.
  String? get title {
    final t = details['title']?.toString().trim();
    return (t == null || t.isEmpty) ? null : t;
  }

  String get displayTitle => title ?? ephemeralId;

  /// Text used by the local patient search (PS-022).
  String get searchText => [
        ephemeralId,
        activeTriage,
        triageDisplayLabel,
        ...details.values.map((v) => v.toString()),
        ...knownAllergies,
        ...notes.map((n) => n['text']?.toString() ?? ''),
        ...injuries.map((i) => '${i['body_region'] ?? ''} ${i['description'] ?? ''}'),
        ...medications.map((m) => m['drug_name']?.toString() ?? ''),
      ].join(' ').toLowerCase();

  static ProjectedPatient? project(List<PeerScribeEvent> events) {
    if (events.isEmpty) return null;

    // Deterministic order for list-style history: Lamport -> actorId -> eventId.
    final sorted = List<PeerScribeEvent>.from(events)
      ..sort((a, b) {
        if (a.lamportTimestamp != b.lamportTimestamp) {
          return a.lamportTimestamp.compareTo(b.lamportTimestamp);
        }
        if (a.actorId != b.actorId) return a.actorId.compareTo(b.actorId);
        return a.eventId.compareTo(b.eventId);
      });

    final creationEvent = sorted.firstWhere(
      (e) => e.eventType == 'PATIENT_CREATED',
      orElse: () => sorted.first,
    );

    final patient = ProjectedPatient(
      patientId: creationEvent.entityId,
      operationId: creationEvent.operationId,
      ephemeralId: creationEvent.payload['ephemeral_id']?.toString() ?? 'UNKNOWN-00',
      createdBy: creationEvent.actorId,
      creationEventId: creationEvent.eventId,
      createdAtUtc: creationEvent.occurredAtUtc,
      updatedAtUtc: creationEvent.occurredAtUtc,
      vectorClock: {},
      triageHistory: [],
      vitals: [],
      injuries: [],
      medications: [],
      knownAllergies: [],
      notes: [],
      divergenceFlags: [],
      sectorGeohash: creationEvent.payload['sector_geohash']?.toString(),
    );

    final assessments = <PeerScribeEvent>[];

    for (final evt in sorted) {
      if (evt.occurredAtUtc.compareTo(patient.updatedAtUtc) > 0) patient.updatedAtUtc = evt.occurredAtUtc;
      final currentSeq = patient.vectorClock[evt.actorId] ?? 0;
      if (evt.actorSequence > currentSeq) patient.vectorClock[evt.actorId] = evt.actorSequence;

      switch (evt.eventType) {
        case 'PATIENT_UPDATED':
          evt.payload.forEach((k, v) {
            if (v != null && v.toString().isNotEmpty) patient.details[k] = v;
          });
          break;
        case 'VITALS_RECORDED':
          patient.vitals.add({'event_id': evt.eventId, 'timestamp': evt.occurredAtUtc, 'actor_id': evt.actorId, ...evt.payload});
          break;
        case 'INJURY_RECORDED':
          patient.injuries.add({'event_id': evt.eventId, 'timestamp': evt.occurredAtUtc, 'actor_id': evt.actorId, ...evt.payload});
          break;
        case 'MEDICATION_RECORDED':
          patient.medications.add({'event_id': evt.eventId, 'timestamp': evt.occurredAtUtc, 'actor_id': evt.actorId, ...evt.payload});
          break;
        case 'ALLERGY_RECORDED':
          final allergy = evt.payload['allergy']?.toString().trim();
          if (allergy != null && allergy.isNotEmpty && !patient.knownAllergies.contains(allergy)) {
            patient.knownAllergies.add(allergy);
          }
          break;
        case 'OBSERVATION_RECORDED':
          // PS-009: v1.1 dossier wrote `observation`; older tests used `note`; v1.2 writes `text`.
          final text = (evt.payload['text'] ?? evt.payload['observation'] ?? evt.payload['note'] ?? '').toString();
          patient.notes.add({
            'event_id': evt.eventId,
            'timestamp': evt.occurredAtUtc,
            'actor_id': evt.actorId,
            'text': text,
            'source': evt.payload['source']?.toString() ?? 'UNKNOWN',
            if (evt.payload['speech_confidence'] != null) 'speech_confidence': evt.payload['speech_confidence'],
          });
          break;
        case 'LOCATION_OBSERVED':
          patient.locations.add({'event_id': evt.eventId, 'timestamp': evt.occurredAtUtc, 'actor_id': evt.actorId, ...evt.payload});
          final gh = evt.payload['geohash']?.toString();
          if (gh != null && gh.isNotEmpty) patient.sectorGeohash = gh;
          break;
        case 'VAULT_SNAPSHOT_ATTACHED':
          final snapshotAllergies = evt.payload['allergies'] as List?;
          if (snapshotAllergies != null) {
            for (final a in snapshotAllergies) {
              final aStr = a.toString();
              if (!patient.knownAllergies.contains(aStr)) patient.knownAllergies.add(aStr);
            }
          }
          patient.notes.add({
            'event_id': evt.eventId,
            'timestamp': evt.occurredAtUtc,
            'actor_id': evt.actorId,
            'source': 'VAULT_SNAPSHOT',
            'text': '[EMERGENCY ID] Blood: ${evt.payload['blood_group'] ?? 'unknown'} | '
                'Allergies: ${(evt.payload['allergies'] as List?)?.join(', ') ?? 'None'} | '
                'Conditions: ${(evt.payload['critical_conditions'] as List?)?.join(', ') ?? 'None'}',
          });
          break;
        case 'PHOTO_ATTACHED':
          patient.photos.add({
            'event_id': evt.eventId,
            'photo_id': evt.payload['photo_id'] ?? evt.eventId,
            'photo_type': evt.payload['photo_type'] ?? 'WOUND',
            'caption': evt.payload['caption'] ?? '',
            'mime_type': evt.payload['mime_type'] ?? 'image/jpeg',
            'image_base64': evt.payload['image_base64'] ?? '',
            'file_size_bytes': evt.payload['file_size_bytes'] ?? 0,
            'sha256_checksum': evt.payload['sha256_checksum'] ?? '',
            'source': evt.payload['source'] ?? 'UNKNOWN',
            'timestamp': evt.occurredAtUtc,
            'actor_id': evt.actorId,
          });
          break;
        case 'TRIAGE_STATUS_CHANGED':
        case 'DIVERGENCE_RESOLVED':
          final cat = _assessmentCategory(evt);
          if (cat != null) {
            assessments.add(evt);
            patient.triageHistory.add({
              'event_id': evt.eventId,
              'event_type': evt.eventType,
              'actor_id': evt.actorId,
              'actor_role': evt.actorRole,
              'category': cat,
              'protocol': evt.payload['protocol'],
              'rationale': evt.payload['rationale'] ?? evt.payload['clinician_signoff_note'],
              'lamport_timestamp': evt.lamportTimestamp,
              'occurred_at_utc': evt.occurredAtUtc,
            });
          }
          break;
        case 'AUTHORIZATION_FAILED':
          patient.authorizationFailures.add({
            'event_id': evt.eventId,
            'timestamp': evt.occurredAtUtc,
            'actor_id': evt.actorId,
            ...evt.payload,
          });
          break;
      }
    }

    _resolveTriage(patient, assessments, acknowledged: sorted.any((e) => e.eventType == 'DIVERGENCE_ACKNOWLEDGED'));
    return patient;
  }

  static void _resolveTriage(ProjectedPatient patient, List<PeerScribeEvent> assessments, {bool acknowledged = false}) {
    if (assessments.isEmpty) return;
    assert(assessments.every((a) => _assessmentTypes.contains(a.eventType)));

    // Frontier: assessments not causally superseded by any other assessment.
    final frontier = assessments
        .where((a) => !assessments.any((b) => happenedBefore(a, b)))
        .toList();
    final categories = frontier.map(_assessmentCategory).whereType<String>().toSet().toList()..sort();

    final everResolved = assessments.any((a) => a.eventType == 'DIVERGENCE_RESOLVED');
    // Past resolutions stay visible as resolved flags (audit history).
    for (final r in assessments.where((a) => a.eventType == 'DIVERGENCE_RESOLVED')) {
      patient.divergenceFlags.add({
        'flag_id': r.payload['flag_id'] ?? r.eventId,
        'resolved': true,
        'resolved_by': r.actorId,
        'resolved_category': r.payload['resolved_category'],
        'resolution_note': r.payload['clinician_signoff_note'],
        'resolution_event_id': r.eventId,
      });
    }

    if (categories.length == 1) {
      patient.activeTriage = categories.first;
      patient.triageDisplayLabel = categories.first;
      patient.divergenceState = everResolved ? 'RESOLVED' : 'NONE';
      return;
    }

    // Genuinely concurrent, disagreeing assessments: never pick one silently.
    frontier.sort((a, b) => a.eventId.compareTo(b.eventId));
    patient.activeTriage = 'CONFLICT';
    patient.divergentCategories = categories;
    patient.divergenceState = acknowledged ? 'ACKNOWLEDGED' : 'DETECTED';
    patient.triageDisplayLabel = 'UNRESOLVED DIVERGENCE (${categories.join(" vs ")})';
    final severe = categories.contains('RED') && categories.contains('GREEN');
    patient.divergenceFlags.add({
      'flag_id': 'conflict_${sha256.convert(utf8.encode(frontier.map((e) => e.eventId).join("|"))).toString().substring(0, 16)}',
      'resolved': false,
      'conflict_type': 'DIV_TRIAGE_DELTA',
      'severity': severe ? 'CRITICAL' : 'WARNING',
      'categories': categories,
      'conflicting_event_ids': frontier.map((e) => e.eventId).toList(),
      'assessments': frontier
          .map((e) => {
                'event_id': e.eventId,
                'actor_id': e.actorId,
                'actor_role': e.actorRole,
                'category': _assessmentCategory(e),
                'rationale': e.payload['rationale'],
                'occurred_at_utc': e.occurredAtUtc,
              })
          .toList(),
    });
  }
}
