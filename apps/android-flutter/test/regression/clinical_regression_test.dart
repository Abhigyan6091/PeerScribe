// Clinical logic regressions: PS-004, PS-005, PS-007, PS-008, PS-009, PS-010, PS-019, PS-027,
// PS-028, PS-029, plus the v1.1 audit probes P01–P11/P18 inverted to assert correct behaviour.
import 'package:flutter_test/flutter_test.dart';
import 'package:peerscribe_mobile/core/clinical/allergy_checker.dart';
import 'package:peerscribe_mobile/core/clinical/patient_ids.dart';
import 'package:peerscribe_mobile/core/clinical/patient_projection.dart';
import 'package:peerscribe_mobile/core/clinical/patient_repository.dart';
import 'package:peerscribe_mobile/core/clinical/start_triage_engine.dart';
import 'package:peerscribe_mobile/core/protocol/event_model.dart';
import 'package:peerscribe_mobile/core/protocol/event_signing.dart';
import 'package:peerscribe_mobile/core/protocol/roles.dart';
import 'package:peerscribe_mobile/core/sync/semantic_safety_analyzer.dart';
import 'package:peerscribe_mobile/ui/widgets/format.dart';

int _n = 0;
PeerScribeEvent ev(String type, Map<String, dynamic> payload,
    {String actor = 'node_aaaaaaaaaaaaaaaaaaaaaaaa', int? seq, Map<String, int> ctx = const {}, String? role, int? lamport}) {
  _n++;
  return PeerScribeEvent(
    eventId: 'evt_reg_$_n',
    operationId: 'OP_T',
    entityId: 'pt_1',
    eventType: type,
    actorId: actor,
    actorRole: role,
    actorSequence: seq ?? _n,
    lamportTimestamp: lamport ?? _n,
    causalContext: ctx,
    occurredAtUtc: DateTime.utc(2026, 11, 28, 10, 0, _n % 60).toIso8601String(),
    payload: payload,
  );
}

const medA = 'node_aaaaaaaaaaaaaaaaaaaaaaaa';
const medB = 'node_bbbbbbbbbbbbbbbbbbbbbbbb';

void main() {
  group('Triage projection (PS-004, PS-007, PS-027)', () {
    test('P01 fixed: same medic GREEN -> RED projects RED, no conflict', () {
      final p = ProjectedPatient.project([
        ev('PATIENT_CREATED', {'ephemeral_id': 'TAG-AAAA-BBBB'}, seq: 1),
        ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'GREEN'}, seq: 2),
        ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'RED'}, seq: 3),
      ])!;
      expect(p.activeTriage, 'RED');
      expect(p.divergenceState, 'NONE');
      expect(p.triageHistory, hasLength(2));
    });

    test('a different medic who had seen the earlier triage simply updates it', () {
      final create = ev('PATIENT_CREATED', {'ephemeral_id': 'T'}, actor: medA, seq: 1);
      final t1 = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'GREEN'}, actor: medA, seq: 2);
      final t2 = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'RED'}, actor: medB, seq: 1, ctx: {medA: 2});
      expect(ProjectedPatient.project([create, t1, t2])!.activeTriage, 'RED');
    });

    test('concurrent disagreement -> CONFLICT with exactly one resolvable flag', () {
      final create = ev('PATIENT_CREATED', {'ephemeral_id': 'T'}, actor: medA, seq: 1);
      final t1 = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'GREEN'}, actor: medA, seq: 2, ctx: {medA: 1});
      final t2 = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'RED'}, actor: medB, seq: 1, ctx: {medA: 1});
      final p = ProjectedPatient.project([create, t1, t2])!;
      expect(p.activeTriage, 'CONFLICT');
      expect(p.divergentCategories, ['GREEN', 'RED']);
      final open = p.divergenceFlags.where((f) => f['resolved'] != true).toList();
      expect(open, hasLength(1));
      expect(open.single['severity'], 'CRITICAL');
      expect(open.single['conflicting_event_ids'], containsAll([t1.eventId, t2.eventId]));
    });

    test('concurrent agreement is not a conflict', () {
      final create = ev('PATIENT_CREATED', {'ephemeral_id': 'T'}, actor: medA, seq: 1);
      final t1 = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'RED'}, actor: medA, seq: 2, ctx: {medA: 1});
      final t2 = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'RED'}, actor: medB, seq: 1, ctx: {medA: 1});
      expect(ProjectedPatient.project([create, t1, t2])!.activeTriage, 'RED');
    });

    test('P02 fixed: triage after a resolution is not ignored', () {
      final create = ev('PATIENT_CREATED', {'ephemeral_id': 'T'}, actor: medA, seq: 1);
      final t1 = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'GREEN'}, actor: medA, seq: 2, ctx: {medA: 1});
      final t2 = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'RED'}, actor: medB, seq: 1, ctx: {medA: 1});
      final res = ev('DIVERGENCE_RESOLVED', {'resolved_category': 'YELLOW', 'flag_id': 'f'}, actor: medA, seq: 3, ctx: {medA: 2, medB: 1});
      final later = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'BLACK'}, actor: medB, seq: 2, ctx: {medA: 3, medB: 1});
      expect(ProjectedPatient.project([create, t1, t2, res])!.activeTriage, 'YELLOW');
      final after = ProjectedPatient.project([create, t1, t2, res, later])!;
      expect(after.activeTriage, 'BLACK');
      expect(after.divergenceFlags.where((f) => f['resolved'] == true), hasLength(1));
    });

    test('a triage concurrent with a resolution re-opens the conflict instead of disappearing', () {
      final create = ev('PATIENT_CREATED', {'ephemeral_id': 'T'}, actor: medA, seq: 1);
      final t1 = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'GREEN'}, actor: medA, seq: 2, ctx: {medA: 1});
      final t2 = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'RED'}, actor: medB, seq: 1, ctx: {medA: 1});
      final res = ev('DIVERGENCE_RESOLVED', {'resolved_category': 'YELLOW'}, actor: medA, seq: 3, ctx: {medA: 2, medB: 1});
      final unseen = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'RED'}, actor: medB, seq: 2, ctx: {medA: 2, medB: 1});
      final p = ProjectedPatient.project([create, t1, t2, res, unseen])!;
      expect(p.activeTriage, 'CONFLICT');
      expect(p.divergentCategories, containsAll(['YELLOW', 'RED']));
    });

    test('projection is independent of delivery order', () {
      final create = ev('PATIENT_CREATED', {'ephemeral_id': 'T'}, actor: medA, seq: 1);
      final t1 = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'GREEN'}, actor: medA, seq: 2, ctx: {medA: 1});
      final t2 = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'RED'}, actor: medB, seq: 1, ctx: {medA: 1});
      final t3 = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'YELLOW'}, actor: medA, seq: 3, ctx: {medA: 2, medB: 1});
      final orders = [
        [create, t1, t2, t3],
        [t3, t2, t1, create],
        [t2, create, t3, t1],
      ];
      for (final o in orders) {
        expect(ProjectedPatient.project(o)!.activeTriage, 'YELLOW');
      }
    });

    test('safety analyzer flags only concurrent disagreement (PS-027)', () {
      final create = ev('PATIENT_CREATED', {'ephemeral_id': 'T'}, actor: medA, seq: 1);
      final t1 = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'GREEN'}, actor: medA, seq: 2, ctx: {medA: 1});
      final sequential = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'RED'}, actor: medB, seq: 1, ctx: {medA: 2});
      final concurrent = ev('TRIAGE_STATUS_CHANGED', {'triage_category': 'RED'}, actor: medB, seq: 1, ctx: {medA: 1});
      expect(SemanticSafetyAnalyzer.analyzeEvents(existingPatientEvents: [create, t1], incomingEvent: sequential), isNull);
      final d = SemanticSafetyAnalyzer.analyzeEvents(existingPatientEvents: [create, t1], incomingEvent: concurrent);
      expect(d, isNotNull);
      expect(d!.severity, 'CRITICAL');
    });
  });

  group('Observation, photos, roles, identifiers', () {
    test('P03 fixed: observation text is projected for v1.2 and legacy payload keys', () {
      final p = ProjectedPatient.project([
        ev('PATIENT_CREATED', {'ephemeral_id': 'T'}),
        ev('OBSERVATION_RECORDED', {'text': 'Resp 32', 'source': 'MANUAL_ENTRY'}),
        ev('OBSERVATION_RECORDED', {'observation': 'legacy v1.1 note'}),
      ])!;
      expect(p.notes.map((n) => n['text']), ['Resp 32', 'legacy v1.1 note']);
      expect(p.notes.first['source'], 'MANUAL_ENTRY');
    });

    test('P06 fixed: every UI role maps to a wire role the validator accepts (PS-010)', () {
      for (final r in ResponderRole.values) {
        final e = ev('PHOTO_ATTACHED', {'photo_id': 'x'}, role: wireRole(r));
        expect(e.validate(), isEmpty, reason: r.name);
      }
    });

    test('P09 fixed: casualty tags are random, well-formed and do not collide', () {
      final tags = {for (var i = 0; i < 20000; i++) PatientIds.newCasualtyTag()};
      expect(tags.length, greaterThan(19990));
      expect(tags.every(PatientIds.tagPattern.hasMatch), isTrue);
      expect(PatientIds.newEntityId(), isNot(PatientIds.newEntityId()));
    });

    test('P18 fixed: date-only timestamps are rejected and display helpers never throw (PS-019)', () {
      final bad = PeerScribeEvent.fromMap({...ev('PATIENT_CREATED', {}).toMap(), 'occurred_at_utc': '2026-11-27'});
      expect(bad.validate(), isNotEmpty);
      expect(formatUtcTime('2026-11-27'), '--:--');
      expect(formatUtcTime('2026-11-27T10:05:00Z'), '10:05');
      expect(formatUtcTime('garbage'), '--:--');
      expect(formatUtcTime(null), '--:--');
    });

    test('malformed event fields raise FormatException (rejected singly, not a crash)', () {
      expect(() => PeerScribeEvent.fromMap({...ev('PATIENT_CREATED', {}).toMap(), 'lamport_timestamp': 'x'}), throwsFormatException);
      expect(() => PeerScribeEvent.fromMap({...ev('PATIENT_CREATED', {}).toMap(), 'payload': 'x'}), throwsFormatException);
    });

    test('canonical JSON is key-order independent and treats 1.0 as 1 (cross-platform signatures)', () {
      expect(canonicalJson({'b': 1.0, 'a': [2, {'d': true, 'c': null}]}), '{"a":[2,{"c":null,"d":true}],"b":1}');
    });

    test('search matches tag, notes and allergies, all terms required (PS-022)', () {
      final p = ProjectedPatient.project([
        ev('PATIENT_CREATED', {'ephemeral_id': 'TAG-QWER-TY23'}),
        ev('OBSERVATION_RECORDED', {'text': 'open femur fracture'}),
        ev('ALLERGY_RECORDED', {'allergy': 'Penicillin'}),
      ])!;
      expect(PatientRepository.search([p], 'qwer'), hasLength(1));
      expect(PatientRepository.search([p], 'femur penicillin'), hasLength(1));
      expect(PatientRepository.search([p], 'femur latex'), isEmpty);
    });
  });

  group('START and JumpSTART (PS-005, PS-029)', () {
    test('START branches', () {
      Map<String, dynamic> s({bool walk = false, bool breath = true, bool airway = false, int? rr, bool pulse = true, double? crt, bool cmd = true}) =>
          StartTriageEngine.evaluateStart(
              canWalk: walk, breathing: breath, airwayRepositionedBreathing: airway, respirationRate: rr,
              radialPulsePresent: pulse, capillaryRefillSeconds: crt, followsSimpleCommands: cmd);
      expect(s(walk: true)['category'], 'GREEN');
      expect(s(breath: false)['category'], 'BLACK');
      expect(s(breath: false, airway: true)['category'], 'RED');
      expect(s(rr: 36)['category'], 'RED');
      expect(s(rr: 8)['category'], 'RED');
      expect(s(rr: 20, pulse: false)['category'], 'RED');
      expect(s(rr: 20, crt: 3.0)['category'], 'RED');
      expect(s(rr: 20, cmd: false)['category'], 'RED');
      expect(s(rr: 20)['category'], 'YELLOW');
    });

    test('JumpSTART branches', () {
      Map<String, dynamic> j({bool walk = false, bool breath = true, bool airway = false, bool? apPulse, bool rescue = false, int? rr, bool pulse = true, String avpu = 'A'}) =>
          StartTriageEngine.evaluateJumpStart(
              canWalk: walk, breathing: breath, breathingAfterAirwayPositioning: airway, peripheralPulseWhenApneic: apPulse,
              breathingAfterRescueBreaths: rescue, respirationRate: rr, peripheralPulsePresent: pulse, avpu: avpu);
      expect(j(walk: true)['category'], 'GREEN');
      expect(j(breath: false, airway: true)['category'], 'RED');
      expect(j(breath: false, apPulse: false)['category'], 'BLACK');
      expect(j(breath: false, apPulse: true, rescue: true)['category'], 'RED');
      expect(j(breath: false, apPulse: true, rescue: false)['category'], 'BLACK');
      expect(j(rr: 12)['category'], 'RED');
      expect(j(rr: 50)['category'], 'RED');
      expect(j(rr: 30, pulse: false)['category'], 'RED');
      expect(j(rr: 30, avpu: 'P_INAPPROPRIATE')['category'], 'RED');
      expect(j(rr: 30, avpu: 'U')['category'], 'RED');
      expect(j(rr: 30, avpu: 'V')['category'], 'YELLOW');
      expect(j(rr: 30)['protocol'], StartTriageEngine.protocolJumpStart);
    });

    test('form validation requires a plausible respiratory rate when breathing and non-ambulatory', () {
      expect(StartTriageEngine.validateInputs(pediatric: false, canWalk: false, breathing: true, respirationRateText: ''), isNotEmpty);
      expect(StartTriageEngine.validateInputs(pediatric: false, canWalk: false, breathing: true, respirationRateText: '200'), isNotEmpty);
      expect(StartTriageEngine.validateInputs(pediatric: false, canWalk: false, breathing: true, respirationRateText: '24'), isEmpty);
      expect(StartTriageEngine.validateInputs(pediatric: false, canWalk: true, breathing: true), isEmpty);
      expect(StartTriageEngine.validateInputs(pediatric: false, canWalk: false, breathing: true, respirationRateText: '20', capillaryRefillText: 'abc'), isNotEmpty);
    });
  });

  group('Allergy checking (PS-028)', () {
    test('name and same-class matches are flagged', () {
      expect(AllergyChecker.check('Amoxicillin 500mg', ['Penicillin']), isNotNull);
      expect(AllergyChecker.check('Morphine', ['codeine']), isNotNull);
      expect(AllergyChecker.check('Ibuprofen', ['NSAIDs']), isNotNull);
      expect(AllergyChecker.check('Penicillin V', ['penicillin']), isNotNull);
    });

    test('unrelated drugs are not flagged; cross-class rules are deliberately not applied', () {
      expect(AllergyChecker.check('Paracetamol', ['Penicillin']), isNull);
      expect(AllergyChecker.check('Ceftriaxone', ['Penicillin']), isNull);
      expect(AllergyChecker.check('', ['Penicillin']), isNull);
    });

    test('incoming medication conflicting with a documented allergy raises a CRITICAL divergence', () {
      final existing = [
        ev('PATIENT_CREATED', {'ephemeral_id': 'T'}),
        ev('ALLERGY_RECORDED', {'allergy': 'Penicillin'}),
      ];
      final d = SemanticSafetyAnalyzer.analyzeEvents(
          existingPatientEvents: existing, incomingEvent: ev('MEDICATION_RECORDED', {'drug_name': 'Amoxicillin'}));
      expect(d?.conflictType, 'DIV_DRUG_ALLERGY');
    });
  });
}
