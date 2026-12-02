import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Persistence for the 32-byte Ed25519 seed of this installation.
abstract class IdentityKeyStore {
  Future<String?> readSeed();
  Future<void> writeSeed(String seedBase64);
  Future<void> deleteSeed();
}

/// Android Keystore-backed storage (flutter_secure_storage).
class SecureIdentityKeyStore implements IdentityKeyStore {
  static const _alias = 'peerscribe_node_identity_ed25519_seed_v1';
  final FlutterSecureStorage _storage;
  SecureIdentityKeyStore({FlutterSecureStorage? storage})
      : _storage = storage ??
            const FlutterSecureStorage(aOptions: AndroidOptions(encryptedSharedPreferences: true));

  @override
  Future<String?> readSeed() => _storage.read(key: _alias);
  @override
  Future<void> writeSeed(String seedBase64) => _storage.write(key: _alias, value: seedBase64);
  @override
  Future<void> deleteSeed() => _storage.delete(key: _alias);
}

/// Volatile store used by host tests; never used by the production app.
class InMemoryIdentityKeyStore implements IdentityKeyStore {
  String? _seed;
  InMemoryIdentityKeyStore([this._seed]);
  @override
  Future<String?> readSeed() async => _seed;
  @override
  Future<void> writeSeed(String seedBase64) async => _seed = seedBase64;
  @override
  Future<void> deleteSeed() async => _seed = null;
}

class IdentityNotInitializedError extends StateError {
  IdentityNotInitializedError() : super('NodeIdentity.init() must complete before use');
}

/// Per-installation cryptographic identity (PS-006).
///
/// A random Ed25519 key pair is generated on first launch and persisted in secure storage.
/// The node ID is derived from the public key, so two installations can only share a node ID
/// if they share the private key.
class NodeIdentity {
  static final NodeIdentity _instance = NodeIdentity._internal();
  factory NodeIdentity() => _instance;
  NodeIdentity._internal();

  /// Independent identity (dependency injection, e.g. two nodes in one test process).
  NodeIdentity.isolated();

  static final Ed25519 _ed25519 = Ed25519();

  IdentityKeyStore _store = SecureIdentityKeyStore();
  SimpleKeyPair? _keyPair;
  List<int>? _publicKey;
  String? _nodeId;

  bool get isInitialized => _nodeId != null;

  String get nodeId => _nodeId ?? (throw IdentityNotInitializedError());
  List<int> get publicKey => _publicKey ?? (throw IdentityNotInitializedError());
  String get publicKeyBase64 => base64.encode(publicKey);

  /// Short human-readable fingerprint (shown in Settings and the pairing dialog).
  String get fingerprint => fingerprintFor(publicKey);

  /// Loads the persisted identity, or creates one. Safe to call repeatedly.
  Future<void> init({IdentityKeyStore? store}) async {
    if (store != null) {
      _store = store;
      _keyPair = null;
      _nodeId = null;
      _publicKey = null;
    }
    if (_nodeId != null) return;

    var seedB64 = await _store.readSeed();
    if (seedB64 == null || base64.decode(seedB64).length != 32) {
      final rnd = Random.secure();
      seedB64 = base64.encode(List<int>.generate(32, (_) => rnd.nextInt(256)));
      await _store.writeSeed(seedB64);
      final verify = await _store.readSeed();
      if (verify != seedB64) {
        throw StateError('Identity key persistence verification failed');
      }
    }
    _keyPair = await _ed25519.newKeyPairFromSeed(base64.decode(seedB64));
    final pub = await _keyPair!.extractPublicKey();
    _publicKey = pub.bytes;
    _nodeId = nodeIdForPublicKey(_publicKey!);
  }

  /// Destroys the identity (emergency wipe). A new one is generated on next init().
  Future<void> destroy() async {
    await _store.deleteSeed();
    _keyPair = null;
    _publicKey = null;
    _nodeId = null;
  }

  Future<List<int>> sign(List<int> message) async {
    final kp = _keyPair ?? (throw IdentityNotInitializedError());
    final sig = await _ed25519.sign(message, keyPair: kp);
    return sig.bytes;
  }

  static Future<bool> verify(List<int> message, List<int> signature, List<int> publicKey) async {
    if (signature.length != 64 || publicKey.length != 32) return false;
    try {
      return await _ed25519.verify(
        message,
        signature: Signature(signature, publicKey: SimplePublicKey(publicKey, type: KeyPairType.ed25519)),
      );
    } catch (_) {
      return false;
    }
  }

  /// node_ + first 24 hex chars (96 bits) of SHA-256(public key).
  static String nodeIdForPublicKey(List<int> publicKey) =>
      'node_${hash.sha256.convert(publicKey).toString().substring(0, 24)}';

  /// Groups of 4 hex chars of SHA-256(public key), e.g. "3F2A-91C0-77DE-0B14".
  static String fingerprintFor(List<int> publicKey) {
    final h = hash.sha256.convert(publicKey).toString().substring(0, 16).toUpperCase();
    return [for (var i = 0; i < 16; i += 4) h.substring(i, i + 4)].join('-');
  }
}
