import 'dart:convert';

enum ResponderRole {
  participant,
  medicalResponder,
  coordinator,
  transport,
  support
}

const Map<String, List<String>> roleCapabilities = {
  'PARTICIPANT': [
    'RECORD_OBSERVATION',
    'ATTACH_VAULT_SNAPSHOT'
  ],
  'SUPPORT': [
    'RECORD_OBSERVATION',
    'RECORD_VITALS',
    'RECORD_INJURY',
    'ATTACH_VAULT_SNAPSHOT'
  ],
  'TRANSPORT': [
    'RECORD_OBSERVATION',
    'RECORD_VITALS',
    'RECORD_INJURY',
    'ATTACH_VAULT_SNAPSHOT',
    'DISPATCH_TRANSPORT'
  ],
  'MEDICAL_RESPONDER': [
    'RECORD_OBSERVATION',
    'RECORD_VITALS',
    'RECORD_INJURY',
    'ATTACH_VAULT_SNAPSHOT',
    'OVERRIDE_TRIAGE',
    'ADMINISTER_MEDICATION',
    'RESOLVE_DIVERGENCE',
    'DISPATCH_TRANSPORT'
  ],
  'COORDINATOR': [
    'RECORD_OBSERVATION',
    'RECORD_VITALS',
    'RECORD_INJURY',
    'ATTACH_VAULT_SNAPSHOT',
    'OVERRIDE_TRIAGE',
    'ADMINISTER_MEDICATION',
    'RESOLVE_DIVERGENCE',
    'MANAGE_OPERATION',
    'DISPATCH_TRANSPORT'
  ]
};

const Map<String, String> eventRequiredCapabilities = {
  'OBSERVATION_RECORDED': 'RECORD_OBSERVATION',
  'PHOTO_ATTACHED': 'RECORD_OBSERVATION',
  'LOCATION_OBSERVED': 'RECORD_OBSERVATION',
  'PATIENT_UPDATED': 'RECORD_OBSERVATION',
  'VITALS_RECORDED': 'RECORD_VITALS',
  'INJURY_RECORDED': 'RECORD_INJURY',
  'ALLERGY_RECORDED': 'RECORD_INJURY',
  'TRIAGE_STATUS_CHANGED': 'OVERRIDE_TRIAGE',
  'MEDICATION_RECORDED': 'ADMINISTER_MEDICATION',
  'VAULT_SNAPSHOT_ATTACHED': 'ATTACH_VAULT_SNAPSHOT',
  'DIVERGENCE_RESOLVED': 'RESOLVE_DIVERGENCE'
};

/// Event types accepted on the wire (mirrors packages/protocol/schemas/event.schema.json).
const Set<String> knownEventTypes = {
  'PATIENT_CREATED',
  'PATIENT_UPDATED',
  'OBSERVATION_RECORDED',
  'VITALS_RECORDED',
  'INJURY_RECORDED',
  'ALLERGY_RECORDED',
  'TRIAGE_STATUS_CHANGED',
  'MEDICATION_RECORDED',
  'LOCATION_OBSERVED',
  'SOS_CREATED',
  'VAULT_SNAPSHOT_ATTACHED',
  'PHOTO_ATTACHED',
  'DIVERGENCE_ACKNOWLEDGED',
  'DIVERGENCE_RESOLVED',
  'AUTHORIZATION_FAILED',
};

const List<String> validWireRoles = ['PARTICIPANT', 'MEDICAL_RESPONDER', 'COORDINATOR', 'TRANSPORT', 'SUPPORT'];

bool roleHasCapability(String role, String capability) {
  final caps = roleCapabilities[role.toUpperCase()];
  return caps != null && caps.contains(capability);
}

bool canRolePerformEvent(String role, String eventType) {
  final req = eventRequiredCapabilities[eventType];
  if (req == null) return true;
  return roleHasCapability(role, req);
}

/// Full RFC 3339 date-time (date AND time, explicit zone). PS-019: a date-only value such as
/// "2026-11-27" used to pass validation and then crash the casualty list.
final RegExp _rfc3339 =
    RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,9})?(Z|[+-]\d{2}:\d{2})$');

bool isStrictUtcTimestamp(String value) => _rfc3339.hasMatch(value) && DateTime.tryParse(value) != null;

/// Detached Ed25519 signature over the canonical event body (see event_signing.dart).
class EventSignature {
  final String alg;
  final String publicKey; // base64, 32 bytes
  final String sig; // base64, 64 bytes

  const EventSignature({this.alg = 'Ed25519', required this.publicKey, required this.sig});

  Map<String, dynamic> toMap() => {'alg': alg, 'public_key': publicKey, 'sig': sig};

  static EventSignature? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final pk = raw['public_key'];
    final s = raw['sig'];
    if (pk is! String || s is! String) return null;
    return EventSignature(alg: raw['alg']?.toString() ?? 'Ed25519', publicKey: pk, sig: s);
  }
}

/// Invariant Canonical Operational Event Model for PeerScribe.
/// Guarantees binary and wire compatibility with @peerscribe/protocol schemas.
class PeerScribeEvent {
  final int schemaVersion;
  final String eventId;
  final String operationId;
  final String entityId;
  final String eventType;
  final String actorId;
  final String? actorRole;
  final int actorSequence;
  final int lamportTimestamp;
  final Map<String, int> causalContext;
  final String occurredAtUtc;
  final Map<String, dynamic> payload;
  final EventSignature? signature;

  const PeerScribeEvent({
    this.schemaVersion = 1,
    required this.eventId,
    required this.operationId,
    required this.entityId,
    required this.eventType,
    required this.actorId,
    this.actorRole,
    required this.actorSequence,
    required this.lamportTimestamp,
    this.causalContext = const {},
    required this.occurredAtUtc,
    required this.payload,
    this.signature,
  });

  /// Body covered by the signature (every protocol field except the signature itself).
  Map<String, dynamic> toUnsignedMap() {
    final map = <String, dynamic>{
      'schema_version': schemaVersion,
      'event_id': eventId,
      'operation_id': operationId,
      'entity_id': entityId,
      'event_type': eventType,
      'actor_id': actorId,
      'actor_sequence': actorSequence,
      'lamport_timestamp': lamportTimestamp,
      'causal_context': causalContext,
      'occurred_at_utc': occurredAtUtc,
      'payload': payload,
    };
    if (actorRole != null) {
      map['actor_role'] = actorRole;
    }
    return map;
  }

  Map<String, dynamic> toMap() {
    final map = toUnsignedMap();
    if (signature != null) map['signature'] = signature!.toMap();
    return map;
  }

  PeerScribeEvent withSignature(EventSignature sig) => PeerScribeEvent(
        schemaVersion: schemaVersion,
        eventId: eventId,
        operationId: operationId,
        entityId: entityId,
        eventType: eventType,
        actorId: actorId,
        actorRole: actorRole,
        actorSequence: actorSequence,
        lamportTimestamp: lamportTimestamp,
        causalContext: causalContext,
        occurredAtUtc: occurredAtUtc,
        payload: payload,
        signature: sig,
      );

  static int _asInt(Object? v, String field) {
    if (v is int) return v;
    if (v is num && v == v.truncate()) return v.toInt();
    throw FormatException('$field must be an integer');
  }

  static String _asString(Object? v, String field) {
    if (v is String) return v;
    throw FormatException('$field must be a string');
  }

  /// Throws [FormatException] for structurally invalid input, so callers can reject that one
  /// event instead of failing the whole bundle with a TypeError.
  factory PeerScribeEvent.fromMap(Map<String, dynamic> map) {
    final cc = map['causal_context'];
    final causal = <String, int>{};
    if (cc is Map) {
      cc.forEach((k, v) => causal[k.toString()] = _asInt(v, 'causal_context.$k'));
    }
    final payload = map['payload'];
    if (payload is! Map) throw const FormatException('payload must be an object');
    final role = map['actor_role'];
    return PeerScribeEvent(
      schemaVersion: map['schema_version'] == null ? 1 : _asInt(map['schema_version'], 'schema_version'),
      eventId: _asString(map['event_id'], 'event_id'),
      operationId: _asString(map['operation_id'], 'operation_id'),
      entityId: _asString(map['entity_id'], 'entity_id'),
      eventType: _asString(map['event_type'], 'event_type'),
      actorId: _asString(map['actor_id'], 'actor_id'),
      actorRole: role is String ? role : null,
      actorSequence: _asInt(map['actor_sequence'], 'actor_sequence'),
      lamportTimestamp: _asInt(map['lamport_timestamp'], 'lamport_timestamp'),
      causalContext: causal,
      occurredAtUtc: _asString(map['occurred_at_utc'], 'occurred_at_utc'),
      payload: Map<String, dynamic>.from(payload),
      signature: EventSignature.fromMap(map['signature']),
    );
  }

  String toJson() => json.encode(toMap());

  factory PeerScribeEvent.fromJson(String source) =>
      PeerScribeEvent.fromMap(json.decode(source) as Map<String, dynamic>);

  /// Structural + RBAC validation. Signature checks happen in EventVerifier.
  List<String> validate() {
    final errors = <String>[];
    if (schemaVersion != 1) {
      errors.add('Unsupported schema_version: $schemaVersion. Expected: 1');
    }
    if (eventId.trim().isEmpty) errors.add('event_id is required');
    if (operationId.trim().isEmpty) errors.add('operation_id is required');
    if (entityId.trim().isEmpty) errors.add('entity_id is required');
    if (eventType.trim().isEmpty) {
      errors.add('event_type is required');
    } else if (!knownEventTypes.contains(eventType)) {
      errors.add('Unknown event_type: $eventType');
    }
    if (actorId.trim().isEmpty) errors.add('actor_id is required');
    if (actorRole != null) {
      if (!validWireRoles.contains(actorRole!.toUpperCase())) {
        errors.add('Invalid actor_role: $actorRole');
      } else if (!canRolePerformEvent(actorRole!, eventType)) {
        errors.add('Role $actorRole lacks authorization for event $eventType');
      }
    }
    if (actorSequence < 1) errors.add('actor_sequence must be positive integer');
    if (lamportTimestamp < 1) errors.add('lamport_timestamp must be positive integer');
    if (!isStrictUtcTimestamp(occurredAtUtc)) {
      errors.add('occurred_at_utc must be a valid ISO-8601 string (full RFC 3339 date-time with zone)');
    }
    return errors;
  }
}
