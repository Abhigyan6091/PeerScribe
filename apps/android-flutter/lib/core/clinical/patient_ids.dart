import 'dart:math';

import 'package:uuid/uuid.dart';

/// Collision-resistant identifiers (PS-008).
///
/// * Patient entity id: `pt_` + random UUIDv4 (122 random bits).
/// * Human casualty tag: `TAG-XXXX-XXXX` from a 31-symbol alphabet without look-alikes,
///   8 symbols = ~39.6 bits from a CSPRNG. For 10,000 casualties in one operation the chance of
///   any collision is ~6e-5; the UI also shows the entity-id suffix to disambiguate.
class PatientIds {
  static const _uuid = Uuid();
  static const String alphabet = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  static final Random _rnd = Random.secure();

  static String newEntityId() => 'pt_${_uuid.v4().replaceAll('-', '')}';

  static String newCasualtyTag() {
    String block() => List.generate(4, (_) => alphabet[_rnd.nextInt(alphabet.length)]).join();
    return 'TAG-${block()}-${block()}';
  }

  static final RegExp tagPattern = RegExp(r'^TAG-[A-HJKMNP-Z2-9]{4}-[A-HJKMNP-Z2-9]{4}$');
}
