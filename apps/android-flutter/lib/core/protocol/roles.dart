import 'event_model.dart';

/// Single mapping between the UI enum and the wire role strings defined by the protocol
/// schema (PS-010: `medicalResponder.name.toUpperCase()` produced the invalid "MEDICALRESPONDER").
String wireRole(ResponderRole role) {
  switch (role) {
    case ResponderRole.participant:
      return 'PARTICIPANT';
    case ResponderRole.medicalResponder:
      return 'MEDICAL_RESPONDER';
    case ResponderRole.coordinator:
      return 'COORDINATOR';
    case ResponderRole.transport:
      return 'TRANSPORT';
    case ResponderRole.support:
      return 'SUPPORT';
  }
}

ResponderRole? roleFromWire(String? wire) {
  if (wire == null) return null;
  for (final r in ResponderRole.values) {
    if (wireRole(r) == wire.toUpperCase()) return r;
  }
  return null;
}

String roleLabel(ResponderRole role) => wireRole(role).replaceAll('_', ' ');

bool roleCan(ResponderRole role, String capability) => roleHasCapability(wireRole(role), capability);
