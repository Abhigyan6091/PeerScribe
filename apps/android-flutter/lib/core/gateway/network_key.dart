import 'dart:convert';

import 'package:crypto/crypto.dart' as c;

/// The one key of the open PeerScribe responder network (v1.3.1).
///
/// Every PeerScribe installation shares records with every other one over the internet, so all
/// installations use this same key; there are no team codes. It is derived from a fixed public
/// label, so it is NOT a secret:
///  * it keeps records unreadable to people who merely browse the public relays, and lets
///    PeerScribe recognise its own uploads;
///  * anyone who has the PeerScribe app (or reads this source) can decrypt every record.
/// Every record still carries its author's Ed25519 signature, which is verified on download,
/// so records cannot be forged or altered — only read.
class NetworkKey {
  NetworkKey._();
  static final NetworkKey instance = NetworkKey._();

  static const String label = 'PeerScribe open responder network v1';

  final List<int> key = c.sha256.convert(utf8.encode(label)).bytes;

  /// Key id carried in uploads.
  late final String id = c.sha256.convert(key).toString().substring(0, 16);

  /// Relay tag used to publish and find PeerScribe records.
  late final String tag =
      c.Hmac(c.sha256, key).convert(utf8.encode('peerscribe-network-tag-v1')).toString().substring(0, 32);
}
