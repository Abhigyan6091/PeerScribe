import 'package:uuid/uuid.dart';

import '../identity/node_identity.dart';
import '../settings/app_settings.dart';
import '../storage/database_helper.dart';
import 'event_model.dart';
import 'event_signing.dart';
import 'roles.dart';

class EventAuthorizationException implements Exception {
  final String message;
  const EventAuthorizationException(this.message);
  @override
  String toString() => message;
}

/// The only way the app authors clinical events.
///
/// Every event gets: this installation's node ID as actor_id (PS-006), the next per-actor
/// sequence number, Lamport time = max(seen)+1, the entity's causal context (vector clock of
/// everything this device had seen for the patient, used to tell sequential updates from
/// concurrent ones, PS-004/PS-027), a wire-valid role (PS-010), and an Ed25519 signature (PS-011).
class EventFactory {
  static const _uuid = Uuid();
  final DatabaseHelper _db;
  final NodeIdentity _identity;
  final AppSettings _settings;

  EventFactory({DatabaseHelper? db, NodeIdentity? identity, AppSettings? settings})
      : _db = db ?? DatabaseHelper(),
        _identity = identity ?? NodeIdentity(),
        _settings = settings ?? AppSettings();

  Future<PeerScribeEvent> build({
    required String entityId,
    required String eventType,
    required Map<String, dynamic> payload,
    ResponderRole? role,
    String? operationId,
    String idPrefix = 'evt',
  }) async {
    final effectiveRole = role ?? _settings.role;
    final wire = wireRole(effectiveRole);
    if (!canRolePerformEvent(wire, eventType)) {
      throw EventAuthorizationException('Role ${roleLabel(effectiveRole)} is not authorised to record $eventType');
    }
    final actor = _identity.nodeId;
    final op = operationId ?? (await _db.getActiveOperation())['operation_id']?.toString() ?? 'OP_MOBILE_TACTICAL_01';
    final seq = await _db.getNextActorSequence(actor);
    final lamport = await _db.getHighestLamportTimestamp() + 1;
    final causal = await _db.getCausalContextForEntity(entityId);

    final unsigned = PeerScribeEvent(
      eventId: '${idPrefix}_${_uuid.v4().replaceAll('-', '')}',
      operationId: op,
      entityId: entityId,
      eventType: eventType,
      actorId: actor,
      actorRole: wire,
      actorSequence: seq,
      lamportTimestamp: lamport,
      causalContext: causal,
      occurredAtUtc: DateTime.now().toUtc().toIso8601String(),
      payload: payload,
    );
    return EventSigner.sign(unsigned, identity: _identity);
  }

  /// Builds, signs and durably stores (event + outbox) in one call.
  Future<PeerScribeEvent> record({
    required String entityId,
    required String eventType,
    required Map<String, dynamic> payload,
    ResponderRole? role,
    String idPrefix = 'evt',
  }) async {
    final e = await build(entityId: entityId, eventType: eventType, payload: payload, role: role, idPrefix: idPrefix);
    final ok = await _db.insertEvent(e);
    if (!ok) throw StateError('Event ${e.eventId} already exists');
    return e;
  }
}
