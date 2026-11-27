import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart' as crypto_pkg;
import 'package:uuid/uuid.dart';
import '../identity/node_identity.dart';
import '../protocol/sync_bundle.dart';
import '../storage/database_helper.dart';
import 'sync_manager.dart';

const int defaultTacticalMobilePort = 4322;
const int maxRequestSizeBytes = 2 * 1024 * 1024; // 2 MB limit
const int maxEventsPerBundle = 500;
const int syncPageEvents = 200;
const int syncPageBytes = 1000000; // raw JSON; AES-GCM + base64 keeps the request < 2 MB
const int maxSyncRounds = 100;
const int sessionTtlMs = 24 * 60 * 60 * 1000; // 24 hours
const int maxTimestampSkewMs = 5 * 60 * 1000; // 5 minutes
const int defaultPairingCodeTtlSeconds = 120;
const int maxFailedPairingAttempts = 3;
const int pairingLockoutMs = 5 * 60 * 1000; // 5 minutes lockout after 3 failed attempts
const int handshakeTtlMs = 60 * 1000; // 60 seconds pending handshake TTL
const int maxPendingHandshakes = 64;
const String lanProtocolVersion = '2';

final crypto_pkg.X25519 _x25519 = crypto_pkg.X25519();

/// RFC 5869 HKDF-SHA256 Key Derivation (single expand block; outputs <= 32 bytes).
List<int> hkdfSha256({
  required List<int> ikm,
  required List<int> salt,
  required List<int> info,
  int length = 32,
}) {
  final prk = Hmac(sha256, salt).convert(ikm).bytes;
  final okm = Hmac(sha256, prk).convert([...info, 1]).bytes;
  return okm.sublist(0, length);
}

/// Derives handshake keys from the X25519 shared secret, bound to the out-of-band pairing
/// code (v1 wire format, compatible with the desktop peer).
Map<String, dynamic> deriveHandshakeKeys({
  required List<int> sharedDH,
  required List<int> clientNonce,
  required List<int> serverNonce,
  required String clientNodeId,
  required String serverNodeId,
  required String pairingPin,
}) {
  final salt = sha256.convert([...clientNonce, ...serverNonce]).bytes;
  final pinBytes = utf8.encode(pairingPin.trim());

  final confirmInfo = [...utf8.encode('PeerScribe-LAN-v2-Confirm-'), ...pinBytes];
  final confirmKey = hkdfSha256(ikm: sharedDH, salt: salt, info: confirmInfo, length: 32);

  final encInfo = [...utf8.encode('PeerScribe-LAN-v2-Enc-$clientNodeId-$serverNodeId-'), ...pinBytes];
  final sessionKey = hkdfSha256(ikm: sharedDH, salt: salt, info: encInfo, length: 32);

  final tokenInfo = [...utf8.encode('PeerScribe-LAN-v2-Auth-$clientNodeId-$serverNodeId-'), ...pinBytes];
  final sessionToken = hkdfSha256(ikm: sharedDH, salt: salt, info: tokenInfo, length: 32);

  final sas = sha256.convert([...sharedDH, ...salt]).toString().substring(0, 6).toUpperCase();

  return {
    'confirmKey': confirmKey,
    'sessionKey': sessionKey,
    'sessionToken': sessionToken,
    'sas': sas,
  };
}

/// Keys for re-authentication of an already-authorized peer (no pairing code; both sides
/// prove possession of their pinned Ed25519 identity keys).
Map<String, List<int>> deriveReauthKeys({
  required List<int> sharedDH,
  required List<int> clientNonce,
  required List<int> serverNonce,
  required String clientNodeId,
  required String serverNodeId,
}) {
  final salt = sha256.convert([...clientNonce, ...serverNonce]).bytes;
  return {
    'sessionKey': hkdfSha256(
        ikm: sharedDH, salt: salt, info: utf8.encode('PeerScribe-LAN-v2-Reauth-Enc-$clientNodeId-$serverNodeId')),
    'sessionToken': hkdfSha256(
        ikm: sharedDH, salt: salt, info: utf8.encode('PeerScribe-LAN-v2-Reauth-Auth-$clientNodeId-$serverNodeId')),
  };
}

/// Computes HMAC-SHA256 authentication proof for pairing confirmation.
List<int> computeAuthProof(List<int> confirmKey, String role, String handshakeId, String firstNodeId, String secondNodeId) {
  final data = utf8.encode('$role:$handshakeId:$firstNodeId:$secondNodeId');
  return Hmac(sha256, confirmKey).convert(data).bytes;
}

/// Binds a long-term identity key to the pairing transcript under the code-derived key.
List<int> computeIdentityProof(List<int> confirmKey, String role, String handshakeId, String identityPubB64) =>
    Hmac(sha256, confirmKey).convert(utf8.encode('$role-IDENTITY:$handshakeId:$identityPubB64')).bytes;

List<int> _reauthTranscript(String role, String clientNodeId, String serverNodeId, String clientEph, String clientNonce,
        String serverEph, String serverNonce, String timestamp) =>
    utf8.encode('PeerScribe-Reauth-v1|$role|$clientNodeId|$serverNodeId|$clientEph|$clientNonce|$serverEph|$serverNonce|$timestamp');

/// Constant-time byte array comparison to prevent timing side channels.
bool timingSafeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  int diff = 0;
  for (int i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

/// Short code alphabet without look-alike characters (no 0/O, 1/I/L).
const String _codeAlphabet = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';

String generatePairingCodeValue() {
  final rnd = Random.secure();
  final chars = List.generate(8, (_) => _codeAlphabet[rnd.nextInt(_codeAlphabet.length)]);
  return '${chars.sublist(0, 4).join()}-${chars.sublist(4).join()}';
}

class LanSyncResult {
  final bool success;
  final String peerAddress;
  final int eventsSent;
  final int eventsReceived;
  final int eventsRejected;
  final int divergencesFlagged;
  final String? errorMessage;
  final String timestamp;
  final String? peerNodeId;

  const LanSyncResult({
    required this.success,
    required this.peerAddress,
    this.eventsSent = 0,
    this.eventsReceived = 0,
    this.eventsRejected = 0,
    this.divergencesFlagged = 0,
    this.errorMessage,
    required this.timestamp,
    this.peerNodeId,
  });

  Map<String, dynamic> toMap() => {
        'success': success,
        'peerAddress': peerAddress,
        'peerNodeId': peerNodeId,
        'eventsSent': eventsSent,
        'eventsReceived': eventsReceived,
        'eventsRejected': eventsRejected,
        'divergencesFlagged': divergencesFlagged,
        'errorMessage': errorMessage,
        'timestamp': timestamp,
      };
}

class PeerRevokedException implements Exception {
  final String nodeId;
  PeerRevokedException(this.nodeId);
  @override
  String toString() => 'Peer $nodeId has been revoked on this device';
}

/// Cross-platform LAN synchronization over a shared IP network (Wi-Fi / hotspot).
///
/// Security model (v1.2):
///  * Pairing requires a short-lived code shown on the host's screen. The code is never sent
///    over the network or radio (PS-001); it only keys the HKDF/HMAC handshake.
///  * Android peers additionally bind their long-term Ed25519 identity keys into the pairing
///    transcript; the peer is then stored as authorized with its pinned key (PS-025).
///  * Authorized peers reconnect with signed re-authentication (no code). Revoked peers are
///    rejected and their live sessions dropped.
///  * Sync never happens with an unpaired peer (PS-002); every protected route requires a
///    live session, token, peer-ID binding, fresh nonce and timestamp.
///  * Bundles are AES-256-GCM encrypted and exchanged in bounded pages (PS-018).
class LanSyncService {
  static final LanSyncService _instance = LanSyncService._internal();
  factory LanSyncService() => _instance;
  LanSyncService._internal()
      : _db = DatabaseHelper(),
        _syncManager = SyncManager(),
        _identity = NodeIdentity();

  /// Independent node (own database, identity and sessions) — dependency injection, used to
  /// run two real peers in one process for phone-to-phone sync tests.
  LanSyncService.isolated({required DatabaseHelper db, required NodeIdentity identity})
      : _db = db,
        _identity = identity,
        _syncManager = SyncManager.isolated(db: db, identity: identity);

  final DatabaseHelper _db;
  final SyncManager _syncManager;
  final NodeIdentity _identity;
  DatabaseHelper get database => _db;
  static final crypto_pkg.AesGcm _aesGcm = crypto_pkg.AesGcm.with256bits();
  static const Uuid _uuid = Uuid();

  HttpServer? _server;
  int _port = defaultTacticalMobilePort;
  String? _nodeIdOverride;

  String? _activePairingCode;
  int _pairingCodeExpiresAt = 0;

  final Map<String, Map<String, dynamic>> _pendingHandshakes = {};
  final Map<String, Map<String, dynamic>> _failedAttempts = {};
  final Map<String, Map<String, dynamic>> _activeSessions = {};
  final Map<String, Map<String, dynamic>> _clientSessions = {};
  final List<Map<String, dynamic>> _rejectedEventsLog = [];

  final _peersChanged = StreamController<void>.broadcast();
  Stream<void> get peersChanged => _peersChanged.stream;

  /// Emitted on the HOST when a device pairs with it, so the host can show the same
  /// verification code (SAS) the client shows.
  final _incomingPairings = StreamController<Map<String, String>>.broadcast();
  Stream<Map<String, String>> get incomingPairings => _incomingPairings.stream;

  int get port => _port;
  String get nodeId => _nodeIdOverride ?? (_identity.isInitialized ? _identity.nodeId : 'node_uninitialized');
  bool get isListening => _server != null;
  List<Map<String, dynamic>> get rejectedEventsLog => List.unmodifiable(_rejectedEventsLog);

  /// The active pairing code, or '' when none is active.
  String get pairingPin => isPinActive() ? _activePairingCode! : '';
  int get pairingCodeSecondsLeft =>
      isPinActive() ? ((_pairingCodeExpiresAt - DateTime.now().millisecondsSinceEpoch) / 1000).ceil() : 0;

  /// Test-only identity override (used by protocol tests that impersonate fixed node IDs).
  void setNodeId(String id) => _nodeIdOverride = id;
  void clearNodeIdOverride() => _nodeIdOverride = null;

  void clearClientSessions() => _clientSessions.clear();

  /// Generates a fresh pairing code shown on this device's screen (PS-012).
  String generatePairingCode({int ttlSeconds = defaultPairingCodeTtlSeconds}) =>
      setPairingPin(generatePairingCodeValue(), ttlSeconds: ttlSeconds);

  String setPairingPin(String pin, {int ttlSeconds = defaultPairingCodeTtlSeconds}) {
    _activePairingCode = pin.trim();
    _pairingCodeExpiresAt = DateTime.now().millisecondsSinceEpoch + ttlSeconds * 1000;
    return _activePairingCode!;
  }

  void cancelPairingCode() {
    _activePairingCode = null;
    _pairingCodeExpiresAt = 0;
  }

  bool isPinActive() =>
      _activePairingCode != null &&
      _activePairingCode!.isNotEmpty &&
      DateTime.now().millisecondsSinceEpoch <= _pairingCodeExpiresAt;

  bool _isLockedOut(String clientId) {
    final rec = _failedAttempts[clientId];
    if (rec == null) return false;
    final lockedUntil = rec['lockedUntil'] as int? ?? 0;
    if (DateTime.now().millisecondsSinceEpoch < lockedUntil) return true;
    if ((rec['failedCount'] as int? ?? 0) >= maxFailedPairingAttempts) {
      _failedAttempts.remove(clientId);
    }
    return false;
  }

  void _recordFailedAttempt(String clientId) {
    final rec = _failedAttempts[clientId] ?? {'failedCount': 0, 'lockedUntil': 0};
    final count = (rec['failedCount'] as int? ?? 0) + 1;
    rec['failedCount'] = count;
    if (count >= maxFailedPairingAttempts) {
      rec['lockedUntil'] = DateTime.now().millisecondsSinceEpoch + pairingLockoutMs;
    }
    _failedAttempts[clientId] = rec;
  }

  void _resetFailedAttempts(String clientId) => _failedAttempts.remove(clientId);

  /// Encrypts plaintext or object payload in transit using AES-256-GCM.
  Future<Map<String, String>> encryptPayload(dynamic data, List<int> keyBytes) async {
    final jsonStr = data is String ? data : json.encode(data);
    final secretBox = await _aesGcm.encrypt(utf8.encode(jsonStr), secretKey: crypto_pkg.SecretKey(keyBytes));
    return {
      'ciphertext': base64.encode(secretBox.cipherText),
      'iv': base64.encode(secretBox.nonce),
      'tag': base64.encode(secretBox.mac.bytes),
    };
  }

  /// Decrypts ciphertext in transit verifying 128-bit authentication tag.
  Future<dynamic> decryptPayload(Map<String, dynamic> encryptedObj, List<int> keyBytes) async {
    final ciphertextBase64 = encryptedObj['ciphertext'] as String?;
    final ivBase64 = encryptedObj['iv'] as String?;
    final tagBase64 = (encryptedObj['tag'] ?? encryptedObj['auth_tag']) as String?;
    if (ciphertextBase64 == null || ivBase64 == null || tagBase64 == null) {
      throw const FormatException('Missing required fields in encrypted payload (iv, tag, ciphertext)');
    }
    final secretBox = crypto_pkg.SecretBox(
      base64.decode(ciphertextBase64),
      nonce: base64.decode(ivBase64),
      mac: crypto_pkg.Mac(base64.decode(tagBase64)),
    );
    final decryptedBytes = await _aesGcm.decrypt(secretBox, secretKey: crypto_pkg.SecretKey(keyBytes));
    return json.decode(utf8.decode(decryptedBytes));
  }

  // ---------------------------------------------------------------------------
  // Authorized peer registry
  // ---------------------------------------------------------------------------

  Future<List<Map<String, dynamic>>> getAuthorizedPeers() => _db.getPeers(includeRevoked: false);
  Future<List<Map<String, dynamic>>> getAllPeers() => _db.getPeers();

  Future<bool> isPeerAuthorized(String peerNodeId) async {
    final p = await _db.getPeer(peerNodeId);
    return p != null && p['node_id'] == peerNodeId && (p['revoked'] as int? ?? 0) == 0 && p['pairing_status'] == 'PAIRED';
  }

  Future<void> _storeAuthorizedPeer({
    required String peerNodeId,
    required String address,
    required int port,
    String? identityPub,
    String medium = 'LAN',
  }) async {
    final now = DateTime.now().toUtc().toIso8601String();
    final existing = await _db.getPeer(peerNodeId);
    await _db.savePeer({
      'node_id': peerNodeId,
      'device_name': existing?['device_name'],
      'address': address,
      'port': port,
      'medium': medium,
      'pairing_status': 'PAIRED',
      'session_id': null,
      'session_token': null,
      'session_key_base64': null,
      'last_seen_utc': now,
      'identity_public_key': identityPub,
      'authorized_at_utc': now,
      'revoked': 0,
      'last_sync_utc': existing?['last_sync_utc'],
      'retry_count': 0,
      'next_retry_utc': null,
    });
    _peersChanged.add(null);
  }

  /// Revokes a peer (PS-025): it can no longer re-authenticate, its live server sessions are
  /// dropped immediately and our client sessions to it are forgotten.
  Future<void> revokePeer(String peerNodeId) async {
    await _db.updatePeerFields(peerNodeId, {'revoked': 1, 'pairing_status': 'REVOKED'});
    _activeSessions.removeWhere((_, s) => s['peerId'] == peerNodeId);
    _clientSessions.removeWhere((_, s) => s['serverNodeId'] == peerNodeId);
    _peersChanged.add(null);
  }

  /// Removes a peer entirely (also revokes any live sessions).
  Future<void> removePeer(String peerNodeId) async {
    _activeSessions.removeWhere((_, s) => s['peerId'] == peerNodeId);
    _clientSessions.removeWhere((_, s) => s['serverNodeId'] == peerNodeId);
    await _db.deletePeer(peerNodeId);
    _peersChanged.add(null);
  }

  /// Drops every session (used by emergency wipe and DORMANT mode).
  void dropAllSessions() {
    _activeSessions.clear();
    _clientSessions.clear();
    _pendingHandshakes.clear();
    cancelPairingCode();
  }

  // ---------------------------------------------------------------------------
  // Server
  // ---------------------------------------------------------------------------

  /// Starts the embedded HTTP server. Discovery is started separately by the network
  /// controller so that DORMANT mode can keep every radio silent (PS-026).
  Future<int> startServer({int port = defaultTacticalMobilePort}) async {
    if (_server != null) return _port;
    try {
      _server = await HttpServer.bind(InternetAddress.anyIPv4, port);
    } catch (_) {
      _server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    }
    _port = _server!.port;
    _server!.listen(_handleIncomingRequest);
    return _port;
  }

  Future<int> ensureServerRunning() async {
    if (_server == null) return startServer(port: _port);
    return _port;
  }

  Future<void> stopServer() async {
    if (_server != null) {
      await _server!.close(force: true);
      _server = null;
    }
  }

  /// Returns a list of active non-loopback IPv4 addresses assigned to this device.
  Future<List<String>> getLocalIpAddresses() async {
    try {
      final interfaces = await NetworkInterface.list(includeLoopback: false, type: InternetAddressType.IPv4);
      return [
        for (final iface in interfaces)
          for (final addr in iface.addresses)
            if (!addr.isLoopback && addr.address.isNotEmpty) addr.address
      ];
    } catch (e) {
      return [];
    }
  }

  Future<void> _json(HttpResponse r, int status, Map<String, dynamic> body) async {
    r.statusCode = status;
    r.headers.contentType = ContentType.json;
    r.write(json.encode(body));
    await r.close();
  }

  void _prunePendingHandshakes() {
    final now = DateTime.now().millisecondsSinceEpoch;
    _pendingHandshakes.removeWhere((_, h) => (h['expiresAt'] as int) < now);
  }

  void _handleIncomingRequest(HttpRequest request) async {
    final response = request.response;
    response.headers.set('Access-Control-Allow-Origin', '*');
    response.headers.set('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
    response.headers.set('Access-Control-Allow-Headers',
        'Content-Type, X-PeerScribe-Session, X-PeerScribe-Token, X-PeerScribe-Peer-Id, X-PeerScribe-Nonce, X-PeerScribe-Timestamp');

    if (request.method == 'OPTIONS') {
      response.statusCode = HttpStatus.noContent;
      await response.close();
      return;
    }

    final path = request.uri.path;
    final clientIp = request.connectionInfo?.remoteAddress.address ?? 'unknown';

    try {
      if (request.contentLength > maxRequestSizeBytes) {
        return _json(response, HttpStatus.requestEntityTooLarge, {'error': 'Payload Too Large: Exceeds 2 MB limit'});
      }

      // GET /api/v1/sync/info — minimal discovery metadata (PS-035): no IPs, outbox size,
      // operation, secrets or tokens.
      if (path == '/api/v1/sync/info' && request.method == 'GET') {
        return _json(response, HttpStatus.ok, {
          'status': 'OK',
          'nodeId': nodeId,
          'platform': 'android-flutter',
          'protocolVersion': lanProtocolVersion,
          'port': _port,
          'requiresPairing': true,
        });
      }

      final bodyBytes = <int>[];
      await for (final chunk in request) {
        bodyBytes.addAll(chunk);
        if (bodyBytes.length > maxRequestSizeBytes) {
          return _json(response, HttpStatus.requestEntityTooLarge, {'error': 'Payload Too Large: Exceeds 2 MB limit'});
        }
      }

      Map<String, dynamic> jsonBody = {};
      if (bodyBytes.isNotEmpty) {
        try {
          jsonBody = json.decode(utf8.decode(bodyBytes)) as Map<String, dynamic>;
        } catch (_) {
          return _json(response, HttpStatus.badRequest, {'error': 'Malformed JSON payload'});
        }
      }

      if (path == '/api/v1/sync/pair-init' && request.method == 'POST') {
        return _handlePairInit(response, jsonBody, clientIp);
      }
      if (path == '/api/v1/sync/pair-confirm' && request.method == 'POST') {
        return _handlePairConfirm(response, jsonBody, clientIp);
      }
      if (path == '/api/v1/sync/reauth' && request.method == 'POST') {
        return _handleReauth(response, jsonBody, clientIp);
      }
      if (path == '/api/v1/sync/pair' && request.method == 'POST') {
        return _json(response, HttpStatus.badRequest, {
          'error': 'Insecure pairing rejected: Plaintext pairing_pin transmission is prohibited. Use authenticated Diffie-Hellman handshake.'
        });
      }

      if (path == '/api/v1/sync/bundle' || path == '/api/v1/sync/ack') {
        final session = await _authenticateSession(request, response);
        if (session == null) return;
        if (path == '/api/v1/sync/bundle' && request.method == 'POST') {
          return _handleBundle(response, jsonBody, session);
        }
        if (path == '/api/v1/sync/ack' && request.method == 'POST') {
          return _handleAck(response, jsonBody, session);
        }
      }

      return _json(response, HttpStatus.notFound, {'error': 'Not found: $path'});
    } catch (e) {
      // Generic body: internal exception text is not echoed to the network (PS-035).
      return _json(response, HttpStatus.internalServerError, {'error': 'Internal error'});
    }
  }

  Future<void> _handlePairInit(HttpResponse response, Map<String, dynamic> body, String clientIp) async {
    final clientNodeId = body['client_node_id'] as String?;
    final clientEphemeralPubBase64 = body['client_ephemeral_pub'] as String?;
    final clientNonceBase64 = body['client_nonce'] as String?;
    final clientIdentityPub = body['client_identity_pub'] as String?;

    if (clientNodeId == null || clientEphemeralPubBase64 == null || clientNonceBase64 == null) {
      return _json(response, HttpStatus.badRequest, {
        'error': 'Missing required handshake initialization fields (client_node_id, client_ephemeral_pub, client_nonce)'
      });
    }
    if (_isLockedOut(clientNodeId) || _isLockedOut(clientIp)) {
      return _json(response, HttpStatus.tooManyRequests, {'error': 'Too many failed pairing attempts. Lockout in effect.'});
    }
    if (!isPinActive()) {
      return _json(response, HttpStatus.unauthorized,
          {'error': 'Pairing authorization window is closed or expired. Request a new PIN on the host device.'});
    }
    if (clientIdentityPub != null) {
      List<int> pub;
      try {
        pub = base64.decode(clientIdentityPub);
      } catch (_) {
        pub = const [];
      }
      if (pub.length != 32 || NodeIdentity.nodeIdForPublicKey(pub) != clientNodeId) {
        return _json(response, HttpStatus.badRequest, {'error': 'client_identity_pub does not match client_node_id'});
      }
    }

    List<int> clientPubBytes;
    List<int> clientNonceBytes;
    try {
      clientPubBytes = base64.decode(clientEphemeralPubBase64);
      clientNonceBytes = base64.decode(clientNonceBase64);
    } catch (_) {
      return _json(response, HttpStatus.badRequest, {'error': 'Malformed base64 handshake fields'});
    }
    if (clientPubBytes.length != 32) {
      return _json(response, HttpStatus.badRequest, {'error': 'Malformed client_ephemeral_pub: must be 32 bytes base64'});
    }

    _prunePendingHandshakes();
    if (_pendingHandshakes.length >= maxPendingHandshakes) {
      return _json(response, HttpStatus.tooManyRequests, {'error': 'Too many pending handshakes'});
    }

    final serverEphemeral = await _x25519.newKeyPair();
    final serverPub = await serverEphemeral.extractPublicKey();
    final serverNonceBytes = List<int>.generate(32, (_) => Random.secure().nextInt(256));
    final sharedSecretKey = await _x25519.sharedSecretKey(
      keyPair: serverEphemeral,
      remotePublicKey: crypto_pkg.SimplePublicKey(clientPubBytes, type: crypto_pkg.KeyPairType.x25519),
    );
    final sharedDH = await sharedSecretKey.extractBytes();

    final derived = deriveHandshakeKeys(
      sharedDH: sharedDH,
      clientNonce: clientNonceBytes,
      serverNonce: serverNonceBytes,
      clientNodeId: clientNodeId,
      serverNodeId: nodeId,
      pairingPin: _activePairingCode!,
    );

    final handshakeId = 'hs_${_uuid.v4()}';
    _pendingHandshakes[handshakeId] = {
      'handshakeId': handshakeId,
      'clientNodeId': clientNodeId,
      'clientIp': clientIp,
      'clientIdentityPub': clientIdentityPub,
      'confirmKey': derived['confirmKey'],
      'sessionKey': derived['sessionKey'],
      'sessionToken': base64.encode(derived['sessionToken'] as List<int>),
      'sas': derived['sas'],
      'expiresAt': DateTime.now().millisecondsSinceEpoch + handshakeTtlMs,
    };

    final resp = <String, dynamic>{
      'status': 'INITIATED',
      'handshake_id': handshakeId,
      'server_node_id': nodeId,
      'server_ephemeral_pub': base64.encode(serverPub.bytes),
      'server_nonce': base64.encode(serverNonceBytes),
      'sas': derived['sas'],
      'expires_in_seconds': handshakeTtlMs ~/ 1000,
    };
    if (_identity.isInitialized && _nodeIdOverride == null) {
      resp['server_identity_pub'] = _identity.publicKeyBase64;
    }
    return _json(response, HttpStatus.ok, resp);
  }

  Future<void> _handlePairConfirm(HttpResponse response, Map<String, dynamic> body, String clientIp) async {
    final handshakeId = body['handshake_id'] as String?;
    final clientNodeId = body['client_node_id'] as String?;
    final clientProofBase64 = body['client_proof'] as String?;

    if (handshakeId == null || clientNodeId == null || clientProofBase64 == null) {
      return _json(response, HttpStatus.badRequest,
          {'error': 'Missing required handshake confirmation fields (handshake_id, client_node_id, client_proof)'});
    }
    if (_isLockedOut(clientNodeId) || _isLockedOut(clientIp)) {
      return _json(response, HttpStatus.tooManyRequests, {'error': 'Too many failed pairing attempts. Lockout in effect.'});
    }

    final pending = _pendingHandshakes[handshakeId];
    if (pending == null || DateTime.now().millisecondsSinceEpoch > (pending['expiresAt'] as int)) {
      _pendingHandshakes.remove(handshakeId);
      return _json(response, HttpStatus.unauthorized, {'error': 'Handshake session expired or invalid. Please re-initiate pairing.'});
    }
    if (pending['clientNodeId'] != clientNodeId) {
      _recordFailedAttempt(clientNodeId);
      return _json(response, HttpStatus.forbidden, {'error': 'Forbidden: Client identity does not match handshake initialization'});
    }

    final confirmKey = pending['confirmKey'] as List<int>;
    final expectedClientProof = computeAuthProof(confirmKey, 'CLIENT-PROOF', handshakeId, clientNodeId, nodeId);
    List<int> providedProof;
    try {
      providedProof = base64.decode(clientProofBase64);
    } catch (_) {
      providedProof = const [];
    }

    final clientIdentityPub = pending['clientIdentityPub'] as String?;
    var identityOk = true;
    if (clientIdentityPub != null) {
      final idProof = body['client_identity_proof'] as String?;
      identityOk = idProof != null &&
          timingSafeEquals(base64.decode(idProof), computeIdentityProof(confirmKey, 'CLIENT', handshakeId, clientIdentityPub));
    }

    if (!timingSafeEquals(providedProof, expectedClientProof) || !identityOk) {
      _pendingHandshakes.remove(handshakeId);
      _recordFailedAttempt(clientNodeId);
      _recordFailedAttempt(clientIp);
      return _json(response, HttpStatus.unauthorized, {'error': 'Invalid pairing authorization proof.'});
    }

    final serverProof = computeAuthProof(confirmKey, 'SERVER-PROOF', handshakeId, nodeId, clientNodeId);
    final sessionId = 'sess_${_uuid.v4()}';
    _activeSessions[sessionId] = _newServerSession(
        sessionId, clientNodeId, pending['sessionKey'] as List<int>, pending['sessionToken'] as String);

    _pendingHandshakes.remove(handshakeId);
    _resetFailedAttempts(clientNodeId);
    _resetFailedAttempts(clientIp);
    cancelPairingCode(); // single use
    _incomingPairings.add({'peerNodeId': clientNodeId, 'sas': pending['sas'] as String});

    await _storeAuthorizedPeer(
      peerNodeId: clientNodeId,
      address: clientIp,
      port: (body['client_port'] as num?)?.toInt() ?? defaultTacticalMobilePort,
      identityPub: clientIdentityPub,
    );

    final resp = <String, dynamic>{
      'status': 'PAIRED',
      'session_id': sessionId,
      'server_proof': base64.encode(serverProof),
      'server_node_id': nodeId,
      'expires_in_seconds': sessionTtlMs ~/ 1000,
    };
    if (_identity.isInitialized && _nodeIdOverride == null) {
      resp['server_identity_proof'] =
          base64.encode(computeIdentityProof(confirmKey, 'SERVER', handshakeId, _identity.publicKeyBase64));
    }
    return _json(response, HttpStatus.ok, resp);
  }

  Map<String, dynamic> _newServerSession(String sessionId, String peerId, List<int> key, String token) => {
        'sessionId': sessionId,
        'peerId': peerId,
        'sessionKey': key,
        'sessionToken': token,
        'createdAt': DateTime.now().millisecondsSinceEpoch,
        'expiresAt': DateTime.now().millisecondsSinceEpoch + sessionTtlMs,
        'seenNonces': <String>{},
        'transmittedOutboxEventIds': <String>{},
      };

  Future<void> _handleReauth(HttpResponse response, Map<String, dynamic> body, String clientIp) async {
    final clientNodeId = body['client_node_id'] as String?;
    final clientEph = body['client_ephemeral_pub'] as String?;
    final clientNonce = body['client_nonce'] as String?;
    final ts = body['timestamp'] as String?;
    final sig = body['client_signature'] as String?;
    if (clientNodeId == null || clientEph == null || clientNonce == null || ts == null || sig == null) {
      return _json(response, HttpStatus.badRequest, {'error': 'Missing re-authentication fields'});
    }
    if (_isLockedOut(clientIp)) {
      return _json(response, HttpStatus.tooManyRequests, {'error': 'Lockout in effect.'});
    }
    final peer = await _db.getPeer(clientNodeId);
    final pinned = peer?['identity_public_key'] as String?;
    if (peer == null || peer['node_id'] != clientNodeId || pinned == null ||
        (peer['revoked'] as int? ?? 0) != 0 || peer['pairing_status'] != 'PAIRED') {
      _recordFailedAttempt(clientIp);
      return _json(response, HttpStatus.forbidden, {'error': 'Peer is not authorized on this device. Pair again.'});
    }
    final reqTime = DateTime.tryParse(ts)?.millisecondsSinceEpoch;
    if (reqTime == null || (DateTime.now().millisecondsSinceEpoch - reqTime).abs() > maxTimestampSkewMs) {
      return _json(response, HttpStatus.badRequest, {'error': 'Timestamp outside allowed clock skew'});
    }
    final clientTranscript = _reauthTranscript('CLIENT', clientNodeId, nodeId, clientEph, clientNonce, '', '', ts);
    final ok = await NodeIdentity.verify(clientTranscript, base64.decode(sig), base64.decode(pinned));
    if (!ok) {
      _recordFailedAttempt(clientIp);
      return _json(response, HttpStatus.unauthorized, {'error': 'Invalid re-authentication signature'});
    }
    if (!_identity.isInitialized) {
      return _json(response, HttpStatus.serviceUnavailable, {'error': 'Identity not ready'});
    }

    final serverEphemeral = await _x25519.newKeyPair();
    final serverPub = base64.encode((await serverEphemeral.extractPublicKey()).bytes);
    final serverNonce = base64.encode(List<int>.generate(32, (_) => Random.secure().nextInt(256)));
    final shared = await (await _x25519.sharedSecretKey(
      keyPair: serverEphemeral,
      remotePublicKey: crypto_pkg.SimplePublicKey(base64.decode(clientEph), type: crypto_pkg.KeyPairType.x25519),
    ))
        .extractBytes();
    final keys = deriveReauthKeys(
      sharedDH: shared,
      clientNonce: base64.decode(clientNonce),
      serverNonce: base64.decode(serverNonce),
      clientNodeId: clientNodeId,
      serverNodeId: nodeId,
    );
    final serverSig = await _identity
        .sign(_reauthTranscript('SERVER', clientNodeId, nodeId, clientEph, clientNonce, serverPub, serverNonce, ts));

    final sessionId = 'sess_${_uuid.v4()}';
    _activeSessions[sessionId] =
        _newServerSession(sessionId, clientNodeId, keys['sessionKey']!, base64.encode(keys['sessionToken']!));
    await _db.updatePeerFields(clientNodeId, {'address': clientIp, 'last_seen_utc': DateTime.now().toUtc().toIso8601String()});

    return _json(response, HttpStatus.ok, {
      'status': 'AUTHENTICATED',
      'session_id': sessionId,
      'server_node_id': nodeId,
      'server_ephemeral_pub': serverPub,
      'server_nonce': serverNonce,
      'server_signature': base64.encode(serverSig),
      'expires_in_seconds': sessionTtlMs ~/ 1000,
    });
  }

  /// Validates session headers on protected routes; writes the error response and returns
  /// null when the request must be rejected.
  Future<Map<String, dynamic>?> _authenticateSession(HttpRequest request, HttpResponse response) async {
    final sessionId = request.headers.value('X-PeerScribe-Session');
    final sessionToken = request.headers.value('X-PeerScribe-Token');
    final claimedPeerId = request.headers.value('X-PeerScribe-Peer-Id');
    final requestNonce = request.headers.value('X-PeerScribe-Nonce');
    final requestTimestamp = request.headers.value('X-PeerScribe-Timestamp');

    if ([sessionId, sessionToken, claimedPeerId, requestNonce, requestTimestamp].any((v) => v == null || v.isEmpty)) {
      await _json(response, HttpStatus.unauthorized, {'error': 'Unauthorized: Missing mandatory authentication headers'});
      return null;
    }
    final session = _activeSessions[sessionId];
    if (session == null || DateTime.now().millisecondsSinceEpoch > (session['expiresAt'] as int)) {
      await _json(response, HttpStatus.unauthorized, {'error': 'Unauthorized: Session not found or expired'});
      return null;
    }
    if (session['peerId'] != claimedPeerId) {
      await _json(response, HttpStatus.forbidden,
          {'error': 'Forbidden: Claimed peer identity does not match authenticated session binding'});
      return null;
    }
    if (!timingSafeEquals(utf8.encode(sessionToken!), utf8.encode(session['sessionToken'] as String))) {
      await _json(response, HttpStatus.unauthorized, {'error': 'Unauthorized: Invalid session token'});
      return null;
    }
    // Revocation is enforced on every request, not only at handshake time.
    final peer = await _db.getPeer(claimedPeerId!);
    if (peer != null && peer['node_id'] == claimedPeerId && (peer['revoked'] as int? ?? 0) != 0) {
      _activeSessions.remove(sessionId);
      await _json(response, HttpStatus.forbidden, {'error': 'Forbidden: Peer authorization revoked'});
      return null;
    }
    final reqTime = DateTime.tryParse(requestTimestamp!)?.millisecondsSinceEpoch;
    if (reqTime == null || (DateTime.now().millisecondsSinceEpoch - reqTime).abs() > maxTimestampSkewMs) {
      await _json(response, HttpStatus.badRequest,
          {'error': 'Bad Request: Request timestamp is invalid or exceeds maximum allowable clock skew (5 min)'});
      return null;
    }
    final seenNonces = session['seenNonces'] as Set<String>;
    if (seenNonces.contains(requestNonce)) {
      await _json(response, HttpStatus.conflict, {'error': 'Conflict: Replayed request nonce detected'});
      return null;
    }
    seenNonces.add(requestNonce!);
    if (seenNonces.length > 2000) seenNonces.remove(seenNonces.first);
    return session;
  }

  Future<void> _handleBundle(HttpResponse response, Map<String, dynamic> body, Map<String, dynamic> session) async {
    final sessionKey = session['sessionKey'] as List<int>;
    final peerId = session['peerId'] as String;
    final encryptedPayload = body['encrypted_payload'] as Map<String, dynamic>?;
    if (encryptedPayload == null) {
      return _json(response, HttpStatus.badRequest, {'error': 'Encrypted payload required for clinical sync in transit'});
    }

    Map<String, dynamic> decrypted;
    try {
      decrypted = (await decryptPayload(encryptedPayload, sessionKey)) as Map<String, dynamic>;
    } catch (_) {
      return _json(response, HttpStatus.badRequest, {'error': 'Decryption or authentication tag verification failed'});
    }

    final rawEvents = decrypted['events'] as List? ?? const [];
    if (rawEvents.length > maxEventsPerBundle) {
      return _json(response, HttpStatus.badRequest, {'error': 'Bundle exceeds maximum event limit ($maxEventsPerBundle)'});
    }
    final (events, malformed) = SyncManager.parseEvents(rawEvents);
    final incomingBundle = _bundleFrom(decrypted, events, fallbackOrigin: peerId);

    final ingestResult =
        await _syncManager.ingestBundle(incomingBundle, authenticatedPeerId: peerId, preRejected: malformed);
    _logRejected(ingestResult.rejectedEvents);

    final acknowledgedEventIds = [...ingestResult.acceptedEventIds, ...ingestResult.duplicateEventIds];

    // One bounded page of our outbox back to the peer, excluding its own events and anything
    // already sent in this session.
    final transmitted = session['transmittedOutboxEventIds'] as Set<String>;
    final outBundle = await _syncManager.createOutboxBundle(
      localNodeId: nodeId,
      maxEvents: syncPageEvents,
      maxBytes: syncPageBytes,
      excludeEventIds: transmitted,
      excludeActorId: peerId,
    );
    transmitted.addAll(outBundle.events.map((e) => e.eventId));
    final remaining = await _db.getOutboxPage(limit: 1, excludeEventIds: transmitted, excludeActorId: peerId);

    return _json(response, HttpStatus.ok, {
      'status': 'SUCCESS',
      'acknowledged_event_ids': acknowledgedEventIds,
      'inserted_count': ingestResult.acceptedEventIds.length,
      'duplicate_count': ingestResult.duplicateEventIds.length,
      'rejected_count': ingestResult.rejectedEvents.length,
      'divergences_count': ingestResult.divergencesFlagged,
      'has_more': remaining.isNotEmpty,
      'encrypted_server_bundle': await encryptPayload(outBundle.toMap(), sessionKey),
    });
  }

  Future<void> _handleAck(HttpResponse response, Map<String, dynamic> body, Map<String, dynamic> session) async {
    final ackedIds = (body['acknowledged_event_ids'] as List?)?.whereType<String>().toList() ?? [];
    final transmitted = session['transmittedOutboxEventIds'] as Set<String>;
    final verifiedAcks = ackedIds.where(transmitted.contains).toList();
    if (verifiedAcks.isNotEmpty) {
      await _db.acknowledgeOutboxEvents(verifiedAcks);
      transmitted.removeAll(verifiedAcks);
    }
    return _json(response, HttpStatus.ok, {
      'success': true,
      'acknowledged': verifiedAcks.length,
      'rejected_forged': ackedIds.length - verifiedAcks.length,
    });
  }

  PeerScribeSyncBundle _bundleFrom(Map<String, dynamic> m, List events, {required String fallbackOrigin}) =>
      PeerScribeSyncBundle(
        bundleId: m['bundle_id']?.toString() ?? 'bundle_unknown',
        operationId: m['operation_id']?.toString() ?? 'OP_TACTICAL',
        originNodeId: m['origin_node_id']?.toString() ?? fallbackOrigin,
        priority: m['priority']?.toString() ?? 'CLINICAL_DELTA',
        createdAtUtc: m['created_at_utc']?.toString() ?? DateTime.now().toUtc().toIso8601String(),
        vectorClock: const {},
        events: events.cast(),
      );

  void _logRejected(List<Map<String, dynamic>> rejected) {
    // Diagnostics only: event IDs and reasons, never clinical payloads.
    _rejectedEventsLog.addAll(rejected);
    if (_rejectedEventsLog.length > 500) _rejectedEventsLog.removeRange(0, _rejectedEventsLog.length - 500);
  }

  // ---------------------------------------------------------------------------
  // Client
  // ---------------------------------------------------------------------------

  static String normalizeAddress(String peerAddress) {
    final a = peerAddress.trim();
    return (a.startsWith('http://') || a.startsWith('https://')) ? a : 'http://$a';
  }

  Future<Map<String, dynamic>> _postJson(HttpClient client, Uri uri, Map<String, dynamic> body,
      {Map<String, String> headers = const {}, Duration timeout = const Duration(seconds: 8)}) async {
    final req = await client.postUrl(uri);
    req.headers.contentType = ContentType.json;
    headers.forEach(req.headers.set);
    req.write(json.encode(body));
    final res = await req.close().timeout(timeout);
    final text = await utf8.decodeStream(res);
    if (res.statusCode != HttpStatus.ok) {
      throw HttpException('HTTP ${res.statusCode}: $text', uri: uri);
    }
    return json.decode(text) as Map<String, dynamic>;
  }

  /// Probes a peer address to query discovery info without authenticating.
  Future<Map<String, dynamic>> probePeer(String peerAddress) async {
    final cleanAddress = normalizeAddress(peerAddress);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
    try {
      final req = await client.getUrl(Uri.parse('$cleanAddress/api/v1/sync/info'));
      final res = await req.close().timeout(const Duration(seconds: 4));
      final respBody = await utf8.decodeStream(res);
      if (res.statusCode != HttpStatus.ok) throw HttpException('HTTP ${res.statusCode}: $respBody');
      final data = json.decode(respBody) as Map<String, dynamic>;
      final isPaired = data['nodeId'] is String && await isPeerAuthorized(data['nodeId'] as String);
      return {...data, 'peerAddress': cleanAddress, 'paired': isPaired, 'status': isPaired ? 'PAIRED' : 'PAIRING_REQUIRED'};
    } finally {
      client.close();
    }
  }

  /// Pairs with a peer using the code shown on the peer's screen. The code itself is never
  /// transmitted. Returns session credentials including the SAS for visual confirmation.
  Future<Map<String, dynamic>> pairWithPeer(String peerAddress, String pairingPin) async {
    final cleanAddress = normalizeAddress(peerAddress);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    final useIdentity = _identity.isInitialized && _nodeIdOverride == null;
    try {
      final clientEphemeral = await _x25519.newKeyPair();
      final clientPub = await clientEphemeral.extractPublicKey();
      final clientNonceBytes = List<int>.generate(32, (_) => Random.secure().nextInt(256));

      final initData = await _postJson(client, Uri.parse('$cleanAddress/api/v1/sync/pair-init'), {
        'client_node_id': nodeId,
        'client_ephemeral_pub': base64.encode(clientPub.bytes),
        'client_nonce': base64.encode(clientNonceBytes),
        if (useIdentity) 'client_identity_pub': _identity.publicKeyBase64,
      });

      final serverNodeId = initData['server_node_id'] as String;
      final handshakeId = initData['handshake_id'] as String;
      final serverIdentityPub = initData['server_identity_pub'] as String?;
      if (serverIdentityPub != null &&
          NodeIdentity.nodeIdForPublicKey(base64.decode(serverIdentityPub)) != serverNodeId) {
        throw const HttpException('Peer identity key does not match its node ID');
      }
      final sharedDH = await (await _x25519.sharedSecretKey(
        keyPair: clientEphemeral,
        remotePublicKey: crypto_pkg.SimplePublicKey(base64.decode(initData['server_ephemeral_pub'] as String),
            type: crypto_pkg.KeyPairType.x25519),
      ))
          .extractBytes();

      final derived = deriveHandshakeKeys(
        sharedDH: sharedDH,
        clientNonce: clientNonceBytes,
        serverNonce: base64.decode(initData['server_nonce'] as String),
        clientNodeId: nodeId,
        serverNodeId: serverNodeId,
        pairingPin: pairingPin,
      );
      final confirmKey = derived['confirmKey'] as List<int>;

      final confirmData = await _postJson(client, Uri.parse('$cleanAddress/api/v1/sync/pair-confirm'), {
        'handshake_id': handshakeId,
        'client_node_id': nodeId,
        'client_proof': base64.encode(computeAuthProof(confirmKey, 'CLIENT-PROOF', handshakeId, nodeId, serverNodeId)),
        'client_port': _port,
        if (useIdentity)
          'client_identity_proof':
              base64.encode(computeIdentityProof(confirmKey, 'CLIENT', handshakeId, _identity.publicKeyBase64)),
      });

      final expectedServerProof = computeAuthProof(confirmKey, 'SERVER-PROOF', handshakeId, serverNodeId, nodeId);
      if (!timingSafeEquals(base64.decode(confirmData['server_proof'] as String), expectedServerProof)) {
        throw const HttpException('Peer identity verification failed: Server authentication proof mismatch');
      }
      if (serverIdentityPub != null) {
        final p = confirmData['server_identity_proof'] as String?;
        if (p == null ||
            !timingSafeEquals(base64.decode(p), computeIdentityProof(confirmKey, 'SERVER', handshakeId, serverIdentityPub))) {
          throw const HttpException('Peer identity key was not bound to the pairing code');
        }
      }

      final uri = Uri.parse(cleanAddress);
      await _storeAuthorizedPeer(
        peerNodeId: serverNodeId,
        address: uri.host,
        port: uri.port,
        identityPub: serverIdentityPub,
      );

      final sessionCreds = {
        'sessionId': confirmData['session_id'],
        'sessionToken': base64.encode(derived['sessionToken'] as List<int>),
        'sessionKey': derived['sessionKey'] as List<int>,
        'serverNodeId': serverNodeId,
        'peerAddress': cleanAddress,
        'pairedAt': DateTime.now().millisecondsSinceEpoch,
        'sas': derived['sas'],
        'identityPinned': serverIdentityPub != null,
      };
      _clientSessions[cleanAddress] = sessionCreds;
      return sessionCreds;
    } finally {
      client.close();
    }
  }

  /// Opens a session with an already-authorized peer using signed re-authentication.
  Future<Map<String, dynamic>> reauthenticate(String peerAddress, String peerNodeId) async {
    final peer = await _db.getPeer(peerNodeId);
    if (peer == null || peer['node_id'] != peerNodeId) throw StateError('Unknown peer $peerNodeId');
    if ((peer['revoked'] as int? ?? 0) != 0) throw PeerRevokedException(peerNodeId);
    final pinned = peer['identity_public_key'] as String?;
    if (pinned == null) throw StateError('Peer $peerNodeId has no pinned identity; pair with a code');

    final cleanAddress = normalizeAddress(peerAddress);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final eph = await _x25519.newKeyPair();
      final ephB64 = base64.encode((await eph.extractPublicKey()).bytes);
      final nonceB64 = base64.encode(List<int>.generate(32, (_) => Random.secure().nextInt(256)));
      final ts = DateTime.now().toUtc().toIso8601String();
      final sig = await _identity.sign(_reauthTranscript('CLIENT', nodeId, peerNodeId, ephB64, nonceB64, '', '', ts));

      final data = await _postJson(client, Uri.parse('$cleanAddress/api/v1/sync/reauth'), {
        'client_node_id': nodeId,
        'client_ephemeral_pub': ephB64,
        'client_nonce': nonceB64,
        'timestamp': ts,
        'client_signature': base64.encode(sig),
      });
      if (data['server_node_id'] != peerNodeId) throw const HttpException('Peer answered with a different identity');
      final serverEph = data['server_ephemeral_pub'] as String;
      final serverNonce = data['server_nonce'] as String;
      final ok = await NodeIdentity.verify(
        _reauthTranscript('SERVER', nodeId, peerNodeId, ephB64, nonceB64, serverEph, serverNonce, ts),
        base64.decode(data['server_signature'] as String),
        base64.decode(pinned),
      );
      if (!ok) throw const HttpException('Peer failed identity verification (pinned key mismatch)');

      final shared = await (await _x25519.sharedSecretKey(
        keyPair: eph,
        remotePublicKey: crypto_pkg.SimplePublicKey(base64.decode(serverEph), type: crypto_pkg.KeyPairType.x25519),
      ))
          .extractBytes();
      final keys = deriveReauthKeys(
        sharedDH: shared,
        clientNonce: base64.decode(nonceB64),
        serverNonce: base64.decode(serverNonce),
        clientNodeId: nodeId,
        serverNodeId: peerNodeId,
      );
      final creds = {
        'sessionId': data['session_id'],
        'sessionToken': base64.encode(keys['sessionToken']!),
        'sessionKey': keys['sessionKey']!,
        'serverNodeId': peerNodeId,
        'peerAddress': cleanAddress,
        'pairedAt': DateTime.now().millisecondsSinceEpoch,
        'identityPinned': true,
      };
      _clientSessions[cleanAddress] = creds;
      return creds;
    } finally {
      client.close();
    }
  }

  Map<String, String> _authHeaders(Map<String, dynamic> session) => {
        'X-PeerScribe-Session': session['sessionId'] as String,
        'X-PeerScribe-Token': session['sessionToken'] as String,
        'X-PeerScribe-Peer-Id': nodeId,
        'X-PeerScribe-Nonce': base64.encode(List<int>.generate(16, (_) => Random.secure().nextInt(256))),
        'X-PeerScribe-Timestamp': DateTime.now().toUtc().toIso8601String(),
      };

  /// Synchronizes bidirectionally with a peer, page by page, until both outboxes are drained.
  ///
  /// Requires either an existing session, a pairing code, or that the peer is already
  /// authorized with a pinned identity (signed re-authentication). Never syncs with an
  /// unknown peer (PS-002).
  Future<LanSyncResult> syncWithPeer(String peerAddress, {String? pairingPin, String? expectedPeerNodeId}) async {
    final cleanAddress = normalizeAddress(peerAddress);
    LanSyncResult fail(String msg) => LanSyncResult(
        success: false, peerAddress: cleanAddress, errorMessage: msg, timestamp: DateTime.now().toUtc().toIso8601String());

    Map<String, dynamic>? session = _clientSessions[cleanAddress];
    if (session != null && !await isPeerAuthorized(session['serverNodeId'] as String)) {
      _clientSessions.remove(cleanAddress);
      session = null;
    }
    try {
      if (session == null) {
        if (pairingPin != null && pairingPin.isNotEmpty) {
          session = await pairWithPeer(cleanAddress, pairingPin);
        } else if (expectedPeerNodeId != null && await isPeerAuthorized(expectedPeerNodeId)) {
          session = await reauthenticate(cleanAddress, expectedPeerNodeId);
        } else {
          return fail('Cannot synchronize with unpaired peer $cleanAddress without a pairing PIN');
        }
      }
    } on PeerRevokedException catch (e) {
      return fail(e.toString());
    } catch (e) {
      return fail('Pairing failed: $e');
    }

    final serverNodeId = session['serverNodeId'] as String;
    if (expectedPeerNodeId != null && serverNodeId != expectedPeerNodeId) {
      _clientSessions.remove(cleanAddress);
      return fail('Peer at $cleanAddress is $serverNodeId, expected $expectedPeerNodeId');
    }

    final sessionKey = session['sessionKey'] as List<int>;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    var sent = 0, received = 0, rejectedRemote = 0, divergences = 0;
    final sentIds = <String>{};

    try {
      for (var round = 0; round < maxSyncRounds; round++) {
        final bundle = await _syncManager.createOutboxBundle(
          localNodeId: nodeId,
          maxEvents: syncPageEvents,
          maxBytes: syncPageBytes,
          excludeEventIds: sentIds,
          excludeActorId: serverNodeId,
        );
        final pageIds = bundle.events.map((e) => e.eventId).toList();
        sentIds.addAll(pageIds);

        Map<String, dynamic> resp;
        try {
          resp = await _postJson(
            client,
            Uri.parse('$cleanAddress/api/v1/sync/bundle'),
            {
              'session_id': session['sessionId'],
              'sender_node_id': nodeId,
              'encrypted_payload': await encryptPayload(bundle.toMap(), sessionKey),
            },
            headers: _authHeaders(session),
            timeout: const Duration(seconds: 20),
          );
        } on HttpException catch (e) {
          await _db.markOutboxAttemptFailed(pageIds, reason: 'HTTP');
          if (e.message.startsWith('HTTP 401') || e.message.startsWith('HTTP 403')) _clientSessions.remove(cleanAddress);
          return LanSyncResult(
            success: false,
            peerAddress: cleanAddress,
            peerNodeId: serverNodeId,
            eventsSent: sent,
            eventsReceived: received,
            errorMessage: 'Peer rejected sync: ${e.message.split(':').first}',
            timestamp: DateTime.now().toUtc().toIso8601String(),
          );
        }

        final acks = (resp['acknowledged_event_ids'] as List?)?.whereType<String>().where(pageIds.contains).toList() ?? [];
        await _db.acknowledgeOutboxEvents(acks);
        sent += acks.length;
        rejectedRemote += pageIds.length - acks.length;

        var inbound = 0;
        final enc = resp['encrypted_server_bundle'] as Map<String, dynamic>?;
        if (enc != null) {
          final dec = (await decryptPayload(enc, sessionKey)) as Map<String, dynamic>;
          final (events, malformed) = SyncManager.parseEvents(dec['events'] as List? ?? const []);
          inbound = events.length + malformed.length;
          final r = await _syncManager.ingestBundle(
            _bundleFrom(dec, events, fallbackOrigin: serverNodeId),
            authenticatedPeerId: serverNodeId,
            preRejected: malformed,
          );
          _logRejected(r.rejectedEvents);
          received += r.acceptedEventIds.length;
          divergences += r.divergencesFlagged;
          final clientAcks = [...r.acceptedEventIds, ...r.duplicateEventIds];
          if (clientAcks.isNotEmpty) {
            try {
              await _postJson(client, Uri.parse('$cleanAddress/api/v1/sync/ack'), {'acknowledged_event_ids': clientAcks},
                  headers: _authHeaders(session));
            } catch (_) {
              // Peer keeps those events queued and offers them again next time.
            }
          }
        }

        final serverHasMore = resp['has_more'] == true;
        if (pageIds.isEmpty && !serverHasMore) break;
        if (pageIds.isEmpty && inbound == 0) break;
      }

      await _db.updatePeerFields(serverNodeId, {
        'last_sync_utc': DateTime.now().toUtc().toIso8601String(),
        'last_seen_utc': DateTime.now().toUtc().toIso8601String(),
        'retry_count': 0,
        'next_retry_utc': null,
      });
      _peersChanged.add(null);

      return LanSyncResult(
        success: true,
        peerAddress: cleanAddress,
        peerNodeId: serverNodeId,
        eventsSent: sent,
        eventsReceived: received,
        eventsRejected: rejectedRemote,
        divergencesFlagged: divergences,
        timestamp: DateTime.now().toUtc().toIso8601String(),
      );
    } catch (e) {
      return LanSyncResult(
        success: false,
        peerAddress: cleanAddress,
        peerNodeId: serverNodeId,
        eventsSent: sent,
        eventsReceived: received,
        errorMessage: 'Sync interrupted: ${e.runtimeType}',
        timestamp: DateTime.now().toUtc().toIso8601String(),
      );
    } finally {
      client.close();
    }
  }
}
