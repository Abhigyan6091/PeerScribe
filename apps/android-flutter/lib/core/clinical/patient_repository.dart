import '../protocol/event_factory.dart';
import '../protocol/event_model.dart';
import '../storage/database_helper.dart';
import 'patient_ids.dart';
import 'patient_projection.dart';

const Map<String, int> _triagePriority = {
  'CONFLICT': 0,
  'RED': 1,
  'YELLOW': 2,
  'UNASSESSED': 3,
  'GREEN': 4,
  'BLACK': 5,
};

/// Reads projected patients from SQLite (the UI always shows stored state, not memory).
class PatientRepository {
  final DatabaseHelper _db;
  PatientRepository({DatabaseHelper? db}) : _db = db ?? DatabaseHelper();

  Future<List<ProjectedPatient>> loadAll() async {
    final events = await _db.getAllEvents();
    final grouped = <String, List<PeerScribeEvent>>{};
    for (final e in events) {
      grouped.putIfAbsent(e.entityId, () => []).add(e);
    }
    final patients = <ProjectedPatient>[];
    for (final list in grouped.values) {
      if (!list.any((e) => e.eventType == 'PATIENT_CREATED')) continue; // orphans are not patients
      final p = ProjectedPatient.project(list);
      if (p != null) patients.add(p);
    }
    patients.sort((a, b) {
      final pa = _triagePriority[a.activeTriage] ?? 3;
      final pb = _triagePriority[b.activeTriage] ?? 3;
      if (pa != pb) return pa.compareTo(pb);
      return b.updatedAtUtc.compareTo(a.updatedAtUtc);
    });
    return patients;
  }

  Future<ProjectedPatient?> load(String patientId) async =>
      ProjectedPatient.project(await _db.getEventsForPatient(patientId));

  /// Local search over tag, triage, details, notes, allergies, injuries and medications.
  /// All whitespace-separated terms must match (case-insensitive).
  static List<ProjectedPatient> search(List<ProjectedPatient> patients, String query) {
    final terms = query.toLowerCase().split(RegExp(r'\s+')).where((t) => t.isNotEmpty).toList();
    if (terms.isEmpty) return patients;
    return patients.where((p) {
      final hay = p.searchText;
      return terms.every(hay.contains);
    }).toList();
  }

  /// Creates a casualty record (signed PATIENT_CREATED event).
  Future<String> createPatient({String? sectorGeohash, EventFactory? factory}) async {
    final id = PatientIds.newEntityId();
    await (factory ?? EventFactory()).record(
      entityId: id,
      eventType: 'PATIENT_CREATED',
      payload: {
        'ephemeral_id': PatientIds.newCasualtyTag(),
        if (sectorGeohash != null) 'sector_geohash': sectorGeohash,
      },
    );
    return id;
  }
}
