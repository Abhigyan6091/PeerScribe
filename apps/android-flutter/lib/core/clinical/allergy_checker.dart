/// Drug–allergy conflict check (PS-028).
///
/// Matching rules:
///  1. Name match: either string contains the other (case-insensitive), as before.
///  2. Same-class match: if the documented allergy names a drug class, or a member of a class,
///     every other member of that same class is flagged (e.g. "Penicillin" allergy flags
///     "Amoxicillin"). Membership lists are standard pharmacological classes.
///
/// Deliberately NOT implemented: cross-class reactivity (e.g. penicillin -> cephalosporin),
/// which needs clinical judgement. This list must be reviewed by a pharmacist/clinician and is
/// a safety net only — it never replaces checking the patient.
class AllergyConflict {
  final String allergy;
  final String drug;
  final String reason;
  const AllergyConflict(this.allergy, this.drug, this.reason);
}

class AllergyChecker {
  static const Map<String, List<String>> drugClasses = {
    'penicillin': [
      'penicillin', 'amoxicillin', 'ampicillin', 'piperacillin', 'flucloxacillin', 'dicloxacillin',
      'cloxacillin', 'oxacillin', 'nafcillin', 'benzylpenicillin', 'phenoxymethylpenicillin', 'co-amoxiclav',
    ],
    'cephalosporin': [
      'cephalexin', 'cefalexin', 'cefazolin', 'cefuroxime', 'ceftriaxone', 'cefotaxime', 'ceftazidime',
      'cefepime', 'cefixime', 'cefadroxil',
    ],
    'sulfonamide antibiotic': ['sulfamethoxazole', 'co-trimoxazole', 'sulfadiazine', 'sulfasalazine'],
    'nsaid': ['ibuprofen', 'naproxen', 'diclofenac', 'ketorolac', 'aspirin', 'indomethacin', 'ketoprofen', 'celecoxib'],
    'opioid': ['morphine', 'codeine', 'fentanyl', 'oxycodone', 'hydromorphone', 'tramadol', 'pethidine', 'meperidine', 'diamorphine'],
    'fluoroquinolone': ['ciprofloxacin', 'levofloxacin', 'moxifloxacin', 'ofloxacin', 'norfloxacin'],
    'macrolide': ['erythromycin', 'azithromycin', 'clarithromycin'],
    'tetracycline': ['tetracycline', 'doxycycline', 'minocycline'],
    'aminoglycoside': ['gentamicin', 'amikacin', 'tobramycin', 'streptomycin'],
  };

  static String _norm(String s) => s.toLowerCase().trim();

  static Set<String> _classesOf(String term) {
    final t = _norm(term);
    final out = <String>{};
    drugClasses.forEach((cls, members) {
      if (t.contains(cls) || cls.contains(t) && t.length >= 4) out.add(cls);
      if (members.any((m) => t.contains(m))) out.add(cls);
    });
    return out;
  }

  static AllergyConflict? check(String drug, Iterable<String> allergies) {
    final d = _norm(drug);
    if (d.isEmpty) return null;
    final drugClassesOf = _classesOf(d);
    for (final allergy in allergies) {
      final a = _norm(allergy);
      if (a.isEmpty) continue;
      if (d.contains(a) || a.contains(d)) {
        return AllergyConflict(allergy, drug, 'Drug name matches documented allergy "$allergy".');
      }
      final shared = _classesOf(a).intersection(drugClassesOf);
      if (shared.isNotEmpty) {
        return AllergyConflict(allergy, drug,
            '"$drug" is in the same drug class (${shared.join(", ")}) as documented allergy "$allergy".');
      }
    }
    return null;
  }
}
