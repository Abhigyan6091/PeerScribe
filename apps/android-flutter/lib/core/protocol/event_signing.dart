import 'dart:convert';

import '../identity/node_identity.dart';
import 'event_model.dart';

/// Deterministic JSON: object keys sorted recursively, integral doubles written as integers
/// (so a value that round-trips through a JavaScript peer as `1` instead of `1.0` still
/// verifies), no insignificant whitespace.
String canonicalJson(Object? value) {
  final sb = StringBuffer();
  void write(Object? v) {
    if (v == null || v is bool || v is String) {
      sb.write(json.encode(v));
    } else if (v is num) {
      if (v is double && (v.isNaN || v.isInfinite)) {
        throw const FormatException('Non-finite numbers cannot be signed');
      }
      if (v is double && v == v.truncateToDouble() && v.abs() < 9007199254740992) {
        sb.write(v.toInt());
      } else {
        sb.write(json.encode(v));
      }
    } else if (v is List) {
      sb.write('[');
      for (var i = 0; i < v.length; i++) {
        if (i > 0) sb.write(',');
        write(v[i]);
      }
      sb.write(']');
    } else if (v is Map) {
      final keys = v.keys.map((k) => k.toString()).toList()..sort();
      sb.write('{');
      for (var i = 0; i < keys.length; i++) {
        if (i > 0) sb.write(',');
        sb.write(json.encode(keys[i]));
        sb.write(':');
        write(v[keys[i]]);
      }
      sb.write('}');
    } else {
      throw FormatException('Unsupported JSON value: ${v.runtimeType}');
    }
  }

  write(value);
  return sb.toString();
}

List<int> signingBytes(PeerScribeEvent e) =>
    utf8.encode('PeerScribe-Event-v1\n${canonicalJson(e.toUnsignedMap())}');

class EventSigner {
  /// Signs [event] with this installation's identity. The event's actor_id must be this node.
  static Future<PeerScribeEvent> sign(PeerScribeEvent event, {NodeIdentity? identity}) async {
    final id = identity ?? NodeIdentity();
    if (event.actorId != id.nodeId) {
      throw StateError('Refusing to sign an event authored by ${event.actorId}');
    }
    final sig = await id.sign(signingBytes(event));
    return event.withSignature(EventSignature(publicKey: id.publicKeyBase64, sig: base64.encode(sig)));
  }
}

/// Outcome of the ingest authorization policy for one event.
class EventVerdict {
  final bool accepted;
  final String? reason;
  final bool legacyUnsigned;
  const EventVerdict.accept({this.legacyUnsigned = false})
      : accepted = true,
        reason = null;
  const EventVerdict.reject(this.reason)
      : accepted = false,
        legacyUnsigned = false;
}

/// Ingest policy (PS-011):
/// 1. Structural + RBAC validation must pass.
/// 2. Signed events: the Ed25519 signature must verify, the signing key must hash to actor_id,
///    and capability-gated events must carry an actor_role that holds the capability.
/// 3. Unsigned events are accepted only when they are authored by the authenticated peer that
///    delivered them (legacy v1.1 desktop peers that cannot sign yet). Unsigned events relayed
///    on behalf of anyone else are rejected, so a peer cannot forge other actors' records.
class EventVerifier {
  static Future<EventVerdict> verify(PeerScribeEvent e, {required String? authenticatedPeerId}) async {
    final errors = e.validate();
    if (errors.isNotEmpty) return EventVerdict.reject('Schema validation failed: ${errors.join("; ")}');

    final sig = e.signature;
    if (sig != null) {
      if (sig.alg != 'Ed25519') return EventVerdict.reject('Unsupported signature algorithm ${sig.alg}');
      List<int> pub;
      List<int> sigBytes;
      try {
        pub = base64.decode(sig.publicKey);
        sigBytes = base64.decode(sig.sig);
      } catch (_) {
        return const EventVerdict.reject('Malformed signature encoding');
      }
      if (NodeIdentity.nodeIdForPublicKey(pub) != e.actorId) {
        return const EventVerdict.reject('Signing key does not belong to actor_id');
      }
      final ok = await NodeIdentity.verify(signingBytes(e), sigBytes, pub);
      if (!ok) return const EventVerdict.reject('Invalid event signature');
      if (eventRequiredCapabilities.containsKey(e.eventType) && e.actorRole == null) {
        return EventVerdict.reject('actor_role required for ${e.eventType}');
      }
      return const EventVerdict.accept();
    }

    if (authenticatedPeerId != null && e.actorId == authenticatedPeerId) {
      return const EventVerdict.accept(legacyUnsigned: true);
    }
    return const EventVerdict.reject('Unsigned event not authored by the authenticated peer');
  }
}
