import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart' as crypto_pkg;
import 'package:uuid/uuid.dart';
import '../identity/node_identity.dart';
import '../protocol/sync_bundle.dart';
import '../settings/app_settings.dart';
import '../storage/database_helper.dart';
import '../gateway/team_keyring.dart';
import 'ble_link.dart';
import 'have_summary.dart';
import 'sync_manager.dart';

const int defaultTacticalMobilePort = 4322;
const int maxRequestSizeBytes = 2 * 1024 * 1024; // 2 MB limit
const int maxEventsPerBundle = 500;
const int syncPageEvents = 200;
const int syncPageBytes = 1000000; // raw JSON; AES-GCM + base64 keeps the request < 2 MB
const int blePageEvents = 60;
const int blePageBytes = 150000; // ~200 KB on the air after encryption + base64
const int maxSyncRounds = 200;
const int sessionTtlMs = 24 * 60 * 60 * 1000; // 24 hours
const int maxTimestampSkewMs = 5 * 60 * 1000; // 5 minutes
const int defaultPairingCodeTtlSeconds = 120;
const int maxFailedPairingAttempts = 3;
const int pairingLockoutMs = 5 * 60 * 1000;
const int handshakeTtlMs = 60 * 1000;
const int maxPendingHandshakes = 64;
const String lanProtocolVersion = '3';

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

/// Legacy code-bound handshake keys (desktop 1.1.x compatibility).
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
  final confirmKey = hkdfSha256(ikm: sharedDH, salt: salt, info: [...utf8.encode('PeerScribe-LAN-v2-Confirm-'), ...pinBytes]);
  final sessionKey = hkdfSha256(
      ikm: sharedDH, salt: salt, info: [...utf8.encode('PeerScribe-LAN-v2-Enc-$clientNodeId-$serverNodeId-'), ...pinBytes]);
  final sessionToken = hkdfSha256(
      ikm: sharedDH, salt: salt, info: [...utf8.encode('PeerScribe-LAN-v2-Auth-$clientNodeId-$serverNodeId-'), ...pinBytes]);
  final sas = sha256.convert([...sharedDH, ...salt]).toString().substring(0, 6).toUpperCase();
  return {'confirmKey': confirmKey, 'sessionKey': sessionKey, 'sessionToken': sessionToken, 'sas': sas};
}

/// Session keys for the identity-authenticated handshake ("hello" / reauth).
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

/// Short verification string both sides can display (derived from the session transcript).
String verificationCode(List<int> sharedDH, List<int> clientNonce, List<int> serverNonce) =>
    sha256.convert([...sharedDH, ...clientNonce, ...serverNonce]).toString().substring(0, 6).toUpperCase();

List<int> computeAuthProof(List<int> confirmKey, String role, String handshakeId, String firstNodeId, String secondNodeId) =>
    Hmac(sha256, confirmKey).convert(utf8.encode('$role:$handshakeId:$firstNodeId:$secondNodeId')).bytes;

List<int> computeIdentityProof(List<int> confirmKey, String role, String handshakeId, String identityPubB64) =>
    Hmac(sha256, confirmKey).convert(utf8.encode('$role-IDENTITY:$handshakeId:$identityPubB64')).bytes;

List<int> _reauthTranscript(String role, String clientNodeId, String serverNodeId, String clientEph, String clientNonce,
        String serverEph, String serverNonce, String timestamp) =>
    utf8.encode('PeerScribe-Reauth-v1|$role|$clientNodeId|$serverNodeId|$clientEph|$clientNonce|$serverEph|$serverNonce|$timestamp');

bool timingSafeEquals(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  int diff = 0;
  for (int i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff == 0;
}

const String _codeAlphabet = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';

String generatePairingCodeValue() {
  final rnd = Random.secure();
  final chars = List.generate(8, (_) => _codeAlphabet[rnd.nextInt(_codeAlphabet.length)]);
  return '${chars.sublist(0, 4).join()}-${chars.sublist(4).join()}';
}

/// Interface names that are Wi-Fi / hotspot / Wi-Fi Direct / Ethernet — i.e. reachable by
/// nearby devices. Cellular interfaces (rmnet*, ccmni*, clat, …) carry carrier-NAT addresses
/// that a nearby phone can never reach, so they are never advertised.
bool isLocalNetworkInterface(String name) {
  final n = name.toLowerCase();
  const exclude = ['rmnet', 'ccmni', 'clat', 'v4-', 'pdp', 'tun', 'ppp', 'dummy', 'lo', 'ims', 'rev_rmnet', 'seth', 'radio'];
  if (exclude.any(n.startsWith)) return false;
  return n.contains('wlan') ||
      n.startsWith('ap') ||
      n.startsWith('swlan') ||
      n.startsWith('softap') ||
      n.startsWith('p2p') ||
      n.startsWith('eth') ||
      n.startsWith('en') ||
      n.startsWith('wl') ||
      n.startsWith('br') ||
      n.startsWith('wi-fi') ||
      n.startsWith('wifi') ||
      n.startsWith('local area connection');
}

bool isPrivateIPv4(String ip) {
  final p = ip.split('.').map(int.tryParse).toList();
  if (p.length != 4 || p.any((x) => x == null)) return false;
  final a = p[0]!, b = p[1]!;
  return a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168);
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
  final String transport; // WIFI | BLUETOOTH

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
    this.transport = 'WIFI',
  });

  Map<String, dynamic> toMap() => {
        'success': success,
        'peerAddress': peerAddress,
        'peerNodeId': peerNodeId,
        'transport': transport,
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
  String toString() => 'Device $nodeId is blocked on this phone';
}

/// A way to reach one peer: HTTP over Wi-Fi/hotspot, or the BLE GATT link.
abstract class PeerTransport {
  String get key;
  String get kind; // WIFI | BLUETOOTH
  int get pageEvents;
  int get pageBytes;
  Future<Map<String, dynamic>> postJson(String path, Map<String, dynamic> body,
      {Map<String, String> headers = const {}, Duration timeout = const Duration(seconds: 20)});
  void close();
}

class HttpPeerTransport implements PeerTransport {
  final String baseUrl;
  final HttpClient _client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
  HttpPeerTransport(String address) : baseUrl = LanSyncService.normalizeAddress(address);

  @override
  String get key => baseUrl;
  @override
  String get kind => 'WIFI';
  @override
  int get pageEvents => syncPageEvents;
  @override
  int get pageBytes => syncPageBytes;

  @override
  Future<Map<String, dynamic>> postJson(String path, Map<String, dynamic> body,
      {Map<String, String> headers = const {}, Duration timeout = const Duration(seconds: 20)}) async {
    final uri = Uri.parse('$baseUrl$path');
    final req = await _client.postUrl(uri);
    req.headers.contentType = ContentType.json;
    headers.forEach(req.headers.set);
    req.write(json.encode(body));
    final res = await req.close().timeout(timeout);
    final text = await utf8.decodeStream(res);
    if (res.statusCode != HttpStatus.ok) throw HttpException('HTTP ${res.statusCode}: $text', uri: uri);
    return json.decode(text) as Map<String, dynamic>;
  }

  @override
  void close() => _client.close(force: true);
}

class BlePeerTransport implements PeerTransport {
  final BleLink link;
  final String address;
  BlePeerTransport(this.link, this.address);

  @override
  String get key => 'ble://$address';
  @override
  String get kind => 'BLUETOOTH';
  @override
  int get pageEvents => blePageEvents;
  @override
  int get pageBytes => blePageBytes;

  @override
  Future<Map<String, dynamic>> postJson(String path, Map<String, dynamic> body,
      {Map<String, String> headers = const {}, Duration timeout = const Duration(seconds: 20)}) async {
    // BLE is ~10-50 KB/s: scale the timeout with the payload size.
    final payload = json.encode(body);
    final t = Duration(seconds: max(timeout.inSeconds, 30 + payload.length ~/ 8000));
    final (status, text) = await link.request(address, 'POST', path, headers, payload, timeout: t);
    if (status != 200) throw HttpException('HTTP $status: $text');
    return json.decode(text) as Map<String, dynamic>;
  }

  @override
  void close() {}
}

/// Peer-to-peer clinical sync over Wi-Fi/hotspot (HTTP) or Bluetooth LE (GATT link).
///
/// Connection model (v1.2.1, no pairing codes):
///  * Every installation has an Ed25519 identity; node id = hash of the public key.
///  * "Hello": the connecting device signs an ephemeral X25519 key with its identity key; the
///    other device answers the same way. Both pin each other's identity on first contact
///    (trust on first use) and from then on only that key can act as that node.
///  * New devices are accepted automatically while "Auto-connect" is on (default). With it off,
///    only devices already known, or explicitly allowed on this phone, can connect.
///  * Blocked devices are refused, and their live sessions are dropped immediately.
///  * Every event remains individually signed and verified; bundles are AES-256-GCM encrypted.
///  * The legacy code-based pairing endpoints stay for PeerScribe desktop 1.1.x only.
class LanSyncService {
  static final LanSyncService _instance = LanSyncService._internal();
  factory LanSyncService() => _instance;
  LanSyncService._internal()
      : _db = DatabaseHelper(),
        _syncManager = SyncManager(),
        _identity = NodeIdentity(),
        keyring = TeamKeyring();

  /// Independent node (own database, identity and sessions) — used to run two real peers in
  /// one process for phone-to-phone tests.
  LanSyncService.isolated({required DatabaseHelper db, required NodeIdentity identity, TeamKeyring? keyring})
      : _db = db,
        _identity = identity,
        keyring = keyring ?? TeamKeyring.isolated(InMemoryTeamKeyStore()),
        _syncManager = SyncManager.isolated(db: db, identity: identity);

  final DatabaseHelper _db;
  final SyncManager _syncManager;
  final NodeIdentity _identity;
  DatabaseHelper get database => _db;

  /// Team keys for the internet gateway; exchanged inside the encrypted phone-to-phone sync.
  final TeamKeyring keyring;

  /// What this phone holds, for the "swap what you have" sync.
  Future<HaveSummary> haveSummary() async => HaveSummary.fromSequences(await _db.getHeldSequences());

  Future<Map<String, dynamic>> _extras() async {
    await keyring.load();
    return {'have': (await haveSummary()).toJson(), 'team_keys': keyring.export()};
  }

  static final crypto_pkg.AesGcm _aesGcm = crypto_pkg.AesGcm.with256bits();
  static const Uuid _uuid = Uuid();

  HttpServer? _server;
  int _port = defaultTacticalMobilePort;
  String? _nodeIdOverride;

  /// Whether unknown devices may connect without being explicitly allowed.
  bool Function() autoAccept = () => AppSettings().autoConnect;

  String? _activePairingCode;
  int _pairingCodeExpiresAt = 0;

  final Map<String, Map<String, dynamic>> _pendingHandshakes = {};
  final Map<String, Map<String, dynamic>> _failedAttempts = {};
  final Map<String, Map<String, dynamic>> _activeSessions = {};
  final Map<String, Map<String, dynamic>> _clientSessions = {};
  final List<Map<String, dynamic>> _rejectedEventsLog = [];

  final _peersChanged = StreamController<void>.broadcast();
  Stream<void> get peersChanged => _peersChanged.stream;

  /// Emitted when another device connects to this one (node id, transport, verification code).
  final _incomingConnections = StreamController<Map<String, String>>.broadcast();
  Stream<Map<String, String>> get incomingConnections => _incomingConnections.stream;
  @Deprecated('Use incomingConnections')
  Stream<Map<String, String>> get incomingPairings => _incomingConnections.stream;

  int get port => _port;
  String get nodeId => _nodeIdOverride ?? (_identity.isInitialized ? _identity.nodeId : 'node_uninitialized');
  bool get isListening => _server != null;
  List<Map<String, dynamic>> get rejectedEventsLog => List.unmodifiable(_rejectedEventsLog);

  String get pairingPin => isPinActive() ? _activePairingCode! : '';
  int get pairingCodeSecondsLeft =>
      isPinActive() ? ((_pairingCodeExpiresAt - DateTime.now().millisecondsSinceEpoch) / 1000).ceil() : 0;

  void setNodeId(String id) => _nodeIdOverride = id;
  void clearNodeIdOverride() => _nodeIdOverride = null;
  void clearClientSessions() => _clientSessions.clear();

  /// Legacy (desktop 1.1.x) pairing code. Not used between phones.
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
      _activePairingCode != null && _activePairingCode!.isNotEmpty && DateTime.now().millisecondsSinceEpoch <= _pairingCodeExpiresAt;

  bool _isLockedOut(String clientId) {
    final rec = _failedAttempts[clientId];
    if (rec == null) return false;
    final lockedUntil = rec['lockedUntil'] as int? ?? 0;
    if (DateTime.now().millisecondsSinceEpoch < lockedUntil) return true;
    if ((rec['failedCount'] as int? ?? 0) >= maxFailedPairingAttempts) _failedAttempts.remove(clientId);
    return false;
  }

  void _recordFailedAttempt(String clientId) {
    final rec = _failedAttempts[clientId] ?? {'failedCount': 0, 'lockedUntil': 0};
    final count = (rec['failedCount'] as int? ?? 0) + 1;
    rec['failedCount'] = count;
    if (count >= maxFailedPairingAttempts) rec['lockedUntil'] = DateTime.now().millisecondsSinceEpoch + pairingLockoutMs;
    _failedAttempts[clientId] = rec;
  }

  void _resetFailedAttempts(String clientId) => _failedAttempts.remove(clientId);

  Future<Map<String, String>> encryptPayload(dynamic data, List<int> keyBytes) async {
    final jsonStr = data is String ? data : json.encode(data);
    final box = await _aesGcm.encrypt(utf8.encode(jsonStr), secretKey: crypto_pkg.SecretKey(keyBytes));
    return {
      'ciphertext': base64.encode(box.cipherText),
      'iv': base64.encode(box.nonce),
      'tag': base64.encode(box.mac.bytes),
    };
  }

  Future<dynamic> decryptPayload(Map<String, dynamic> encryptedObj, List<int> keyBytes) async {
    final c = encryptedObj['ciphertext'] as String?;
    final iv = encryptedObj['iv'] as String?;
    final tag = (encryptedObj['tag'] ?? encryptedObj['auth_tag']) as String?;
    if (c == null || iv == null || tag == null) {
      throw const FormatException('Missing required fields in encrypted payload (iv, tag, ciphertext)');
    }
    final box = crypto_pkg.SecretBox(base64.decode(c), nonce: base64.decode(iv), mac: crypto_pkg.Mac(base64.decode(tag)));
    final bytes = await _aesGcm.decrypt(box, secretKey: crypto_pkg.SecretKey(keyBytes));
    return json.decode(utf8.decode(bytes));
  }

  // ---------------------------------------------------------------------------
  // Peer registry
  // ---------------------------------------------------------------------------

  Future<List<Map<String, dynamic>>> getAuthorizedPeers() => _db.getPeers(includeRevoked: false);
  Future<List<Map<String, dynamic>>> getAllPeers() => _db.getPeers();

  Future<bool> isPeerAuthorized(String peerNodeId) async {
    final p = await _db.getPeer(peerNodeId);
    return p != null && p['node_id'] == peerNodeId && (p['revoked'] as int? ?? 0) == 0 && p['pairing_status'] == 'PAIRED';
  }

  Future<bool> isPeerBlocked(String peerNodeId) async {
    final p = await _db.getPeer(peerNodeId);
    return p != null && p['node_id'] == peerNodeId && (p['revoked'] as int? ?? 0) != 0;
  }

  /// Whether a device that is not yet known may connect (auto-connect, or allowed by the user).
  Future<bool> _mayAccept(String peerNodeId) async {
    final p = await _db.getPeer(peerNodeId);
    if (p != null && p['node_id'] == peerNodeId) {
      if ((p['revoked'] as int? ?? 0) != 0) return false;
      if (p['pairing_status'] == 'PAIRED' || p['pairing_status'] == 'ALLOWED') return true;
    }
    return autoAccept();
  }

  Future<void> _storePeer({
    required String peerNodeId,
    String? address,
    int? port,
    String? bleAddress,
    String? identityPub,
    required String medium,
  }) async {
    final now = DateTime.now().toUtc().toIso8601String();
    final existing = await _db.getPeer(peerNodeId);
    final ex = (existing != null && existing['node_id'] == peerNodeId) ? existing : null;
    await _db.savePeer({
      'node_id': peerNodeId,
      'device_name': ex?['device_name'],
      'address': address ?? ex?['address'] ?? '',
      'port': port ?? ex?['port'] ?? defaultTacticalMobilePort,
      'medium': medium,
      'pairing_status': 'PAIRED',
      'session_id': null,
      'session_token': null,
      'session_key_base64': null,
      'last_seen_utc': now,
      'identity_public_key': identityPub ?? ex?['identity_public_key'],
      'authorized_at_utc': ex?['authorized_at_utc'] ?? now,
      'revoked': 0,
      'last_sync_utc': ex?['last_sync_utc'],
      'retry_count': ex?['retry_count'] ?? 0,
      'next_retry_utc': ex?['next_retry_utc'],
      'ble_address': bleAddress ?? ex?['ble_address'],
    });
    _peersChanged.add(null);
  }

  /// Lets a specific device connect even while auto-connect is off.
  Future<void> allowPeer(String peerNodeId, {String? address, int? port, String? bleAddress}) async {
    final existing = await _db.getPeer(peerNodeId);
    if (existing != null && existing['node_id'] == peerNodeId) {
      await _db.updatePeerFields(peerNodeId, {
        'revoked': 0,
        if (existing['pairing_status'] != 'PAIRED') 'pairing_status': 'ALLOWED',
      });
    } else {
      await _db.savePeer({
        'node_id': peerNodeId,
        'address': address ?? '',
        'port': port ?? defaultTacticalMobilePort,
        'medium': bleAddress != null ? 'BLE' : 'LAN',
        'pairing_status': 'ALLOWED',
        'last_seen_utc': DateTime.now().toUtc().toIso8601String(),
        'revoked': 0,
        'ble_address': bleAddress,
      });
    }
    _peersChanged.add(null);
  }

  /// Blocks a device: it can no longer connect and its live sessions are dropped.
  Future<void> revokePeer(String peerNodeId) async {
    final existing = await _db.getPeer(peerNodeId);
    if (existing == null || existing['node_id'] != peerNodeId) {
      await _db.savePeer({
        'node_id': peerNodeId,
        'address': '',
        'port': 0,
        'medium': 'BLE',
        'pairing_status': 'REVOKED',
        'last_seen_utc': DateTime.now().toUtc().toIso8601String(),
        'revoked': 1,
      });
    } else {
      await _db.updatePeerFields(peerNodeId, {'revoked': 1, 'pairing_status': 'REVOKED'});
    }
    _activeSessions.removeWhere((_, s) => s['peerId'] == peerNodeId);
    _clientSessions.removeWhere((_, s) => s['serverNodeId'] == peerNodeId);
    _peersChanged.add(null);
  }

  Future<void> blockPeer(String peerNodeId) => revokePeer(peerNodeId);

  /// Unblocks a device (it will reconnect automatically next time it is seen).
  Future<void> unblockPeer(String peerNodeId) async {
    final p = await _db.getPeer(peerNodeId);
    if (p == null || p['node_id'] != peerNodeId) return;
    await _db.updatePeerFields(peerNodeId, {
      'revoked': 0,
      'pairing_status': p['identity_public_key'] != null ? 'PAIRED' : 'ALLOWED',
      'retry_count': 0,
      'next_retry_utc': null,
    });
    _peersChanged.add(null);
  }

  Future<void> removePeer(String peerNodeId) async {
    _activeSessions.removeWhere((_, s) => s['peerId'] == peerNodeId);
    _clientSessions.removeWhere((_, s) => s['serverNodeId'] == peerNodeId);
    await _db.deletePeer(peerNodeId);
    _peersChanged.add(null);
  }

  void dropAllSessions() {
    _activeSessions.clear();
    _clientSessions.clear();
    _pendingHandshakes.clear();
    cancelPairingCode();
  }

  // ---------------------------------------------------------------------------
  // Server (HTTP adapter + BLE adapter share handleRpc)
  // ---------------------------------------------------------------------------

  Future<int> startServer({int port = defaultTacticalMobilePort}) async {
    if (_server != null) return _port;
    try {
      _server = await HttpServer.bind(InternetAddress.anyIPv4, port);
    } catch (_) {
      _server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    }
    _port = _server!.port;
    _server!.listen(_handleHttp);
    return _port;
  }

  Future<int> ensureServerRunning() async => _server == null ? await startServer(port: _port) : _port;

  Future<void> stopServer() async {
    if (_server != null) {
      await _server!.close(force: true);
      _server = null;
    }
  }

  /// Non-loopback IPv4 addresses on Wi-Fi / hotspot / Ethernet interfaces only. Cellular
  /// carrier addresses are excluded: nearby devices cannot reach them.
  Future<List<String>> getLocalIpAddresses() async {
    try {
      final interfaces = await NetworkInterface.list(includeLoopback: false, type: InternetAddressType.IPv4);
      final out = <String>[];
      for (final iface in interfaces) {
        if (!isLocalNetworkInterface(iface.name)) continue;
        for (final addr in iface.addresses) {
          if (!addr.isLoopback && !addr.isLinkLocal && addr.address.isNotEmpty) out.add(addr.address);
        }
      }
      // Private (RFC 1918) addresses first: those are what hotspots and routers hand out.
      out.sort((a, b) => (isPrivateIPv4(a) ? 0 : 1).compareTo(isPrivateIPv4(b) ? 0 : 1));
      return out;
    } catch (_) {
      return [];
    }
  }

  void _handleHttp(HttpRequest request) async {
    final response = request.response;
    response.headers.set('Access-Control-Allow-Origin', '*');
    response.headers.set('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
    response.headers.set('Access-Control-Allow-Headers',
        'Content-Type, X-PeerScribe-Session, X-PeerScribe-Token, X-PeerScribe-Peer-Id, X-PeerScribe-Nonce, X-PeerScribe-Timestamp');
    Future<void> send(int status, String body) async {
      response.statusCode = status;
      response.headers.contentType = ContentType.json;
      response.write(body);
      await response.close();
    }

    if (request.method == 'OPTIONS') {
      response.statusCode = HttpStatus.noContent;
      await response.close();
      return;
    }
    try {
      if (request.contentLength > maxRequestSizeBytes) {
        return send(HttpStatus.requestEntityTooLarge, json.encode({'error': 'Payload Too Large: Exceeds 2 MB limit'}));
      }
      final bytes = <int>[];
      await for (final chunk in request) {
        bytes.addAll(chunk);
        if (bytes.length > maxRequestSizeBytes) {
          return send(HttpStatus.requestEntityTooLarge, json.encode({'error': 'Payload Too Large: Exceeds 2 MB limit'}));
        }
      }
      final headers = <String, String>{};
      request.headers.forEach((k, v) => headers[k.toLowerCase()] = v.join(','));
      final ip = request.connectionInfo?.remoteAddress.address ?? 'unknown';
      final (status, body) = await handleRpc(request.method, request.uri.path, headers, utf8.decode(bytes), ip);
      return send(status, body);
    } catch (_) {
      return send(HttpStatus.internalServerError, json.encode({'error': 'Internal error'}));
    }
  }

  /// Attaches the Bluetooth GATT data channel to this server.
  void attachBleLink(BleLink link) {
    link.setRequestHandler((method, path, headers, body, remoteId) =>
        handleRpc(method, path, {for (final e in headers.entries) e.key.toLowerCase(): e.value}, body, remoteId));
  }

  /// Transport-independent request handler. [remoteId] is the peer IP (HTTP) or "ble:MAC".
  Future<(int, String)> handleRpc(String method, String path, Map<String, String> headers, String body, String remoteId) async {
    (int, String) r(int s, Map<String, dynamic> b) => (s, json.encode(b));
    try {
      if (body.length > maxRequestSizeBytes) return r(HttpStatus.requestEntityTooLarge, {'error': 'Payload Too Large'});
      if (path == '/api/v1/sync/info' && method == 'GET') {
        return r(HttpStatus.ok, {
          'status': 'OK',
          'nodeId': nodeId,
          'platform': 'android-flutter',
          'protocolVersion': lanProtocolVersion,
          'port': _port,
          'requiresPairing': true,
        });
      }

      Map<String, dynamic> jsonBody = {};
      if (body.isNotEmpty) {
        try {
          jsonBody = json.decode(body) as Map<String, dynamic>;
        } catch (_) {
          return r(HttpStatus.badRequest, {'error': 'Malformed JSON payload'});
        }
      }
      if (method != 'POST') return r(HttpStatus.notFound, {'error': 'Not found: $path'});

      switch (path) {
        case '/api/v1/sync/hello':
        case '/api/v1/sync/reauth':
          return await _handleHello(jsonBody, remoteId);
        case '/api/v1/sync/pair-init':
          return await _handlePairInit(jsonBody, remoteId);
        case '/api/v1/sync/pair-confirm':
          return await _handlePairConfirm(jsonBody, remoteId);
        case '/api/v1/sync/pair':
          return r(HttpStatus.badRequest, {
            'error': 'Insecure pairing rejected: Plaintext pairing_pin transmission is prohibited. Use authenticated Diffie-Hellman handshake.'
          });
        case '/api/v1/sync/bundle':
        case '/api/v1/sync/ack':
          final (session, err) = await _authenticateSession(headers);
          if (session == null) return err!;
          return path == '/api/v1/sync/bundle' ? await _handleBundle(jsonBody, session) : await _handleAck(jsonBody, session);
      }
      return r(HttpStatus.notFound, {'error': 'Not found: $path'});
    } catch (_) {
      return r(HttpStatus.internalServerError, {'error': 'Internal error'});
    }
  }

  (int, String) _err(int s, String msg) => (s, json.encode({'error': msg}));

  void _prunePendingHandshakes() {
    final now = DateTime.now().millisecondsSinceEpoch;
    _pendingHandshakes.removeWhere((_, h) => (h['expiresAt'] as int) < now);
  }

  /// Identity-authenticated connection (no pairing code). Also used to reconnect.
  Future<(int, String)> _handleHello(Map<String, dynamic> body, String remoteId) async {
    final clientNodeId = body['client_node_id'] as String?;
    final clientEph = body['client_ephemeral_pub'] as String?;
    final clientNonce = body['client_nonce'] as String?;
    final ts = body['timestamp'] as String?;
    final sig = body['client_signature'] as String?;
    if (clientNodeId == null || clientEph == null || clientNonce == null || ts == null || sig == null) {
      return _err(HttpStatus.badRequest, 'Missing connection fields');
    }
    if (clientNodeId == nodeId) return _err(HttpStatus.badRequest, 'Cannot connect to self');
    if (_isLockedOut(remoteId)) return _err(HttpStatus.tooManyRequests, 'Lockout in effect.');
    if (!_identity.isInitialized) return _err(HttpStatus.serviceUnavailable, 'Identity not ready');

    final peer = await _db.getPeer(clientNodeId);
    final known = peer != null && peer['node_id'] == clientNodeId;
    if (known && (peer['revoked'] as int? ?? 0) != 0) {
      return _err(HttpStatus.forbidden, 'This device is blocked on the other phone.');
    }

    // Identity key: the pinned one, or the one presented (first contact).
    final pinned = known ? peer['identity_public_key'] as String? : null;
    final presented = body['client_identity_pub'] as String?;
    final pubB64 = pinned ?? presented;
    if (pubB64 == null) return _err(HttpStatus.forbidden, 'Unknown device. Identity key required.');
    List<int> pub;
    try {
      pub = base64.decode(pubB64);
    } catch (_) {
      return _err(HttpStatus.badRequest, 'Malformed identity key');
    }
    if (pub.length != 32 || NodeIdentity.nodeIdForPublicKey(pub) != clientNodeId) {
      _recordFailedAttempt(remoteId);
      return _err(HttpStatus.badRequest, 'Identity key does not match node id');
    }
    if (pinned != null && presented != null && presented != pinned) {
      _recordFailedAttempt(remoteId);
      return _err(HttpStatus.forbidden, 'Identity key changed for this device');
    }
    if (!(known && (peer['pairing_status'] == 'PAIRED' || peer['pairing_status'] == 'ALLOWED')) && !autoAccept()) {
      return _err(HttpStatus.forbidden, 'Auto-connect is off on the other phone. Allow this device there first.');
    }
    final reqTime = DateTime.tryParse(ts)?.millisecondsSinceEpoch;
    if (reqTime == null || (DateTime.now().millisecondsSinceEpoch - reqTime).abs() > maxTimestampSkewMs) {
      return _err(HttpStatus.badRequest, 'Timestamp outside allowed clock skew (check both phones\' time)');
    }
    final ok = await NodeIdentity.verify(
        _reauthTranscript('CLIENT', clientNodeId, nodeId, clientEph, clientNonce, '', '', ts), base64.decode(sig), pub);
    if (!ok) {
      _recordFailedAttempt(remoteId);
      return _err(HttpStatus.unauthorized, 'Invalid identity signature');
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
    final serverSig =
        await _identity.sign(_reauthTranscript('SERVER', clientNodeId, nodeId, clientEph, clientNonce, serverPub, serverNonce, ts));

    final sessionId = 'sess_${_uuid.v4()}';
    _activeSessions[sessionId] =
        _newServerSession(sessionId, clientNodeId, keys['sessionKey']!, base64.encode(keys['sessionToken']!));
    _resetFailedAttempts(remoteId);

    final isBle = remoteId.startsWith('ble:');
    await _storePeer(
      peerNodeId: clientNodeId,
      address: isBle ? null : remoteId,
      port: isBle ? null : (body['client_port'] as num?)?.toInt(),
      bleAddress: isBle ? remoteId.substring(4) : null,
      identityPub: pubB64,
      medium: isBle ? 'BLE' : 'LAN',
    );
    final code = verificationCode(shared, base64.decode(clientNonce), base64.decode(serverNonce));
    _incomingConnections.add({
      'peerNodeId': clientNodeId,
      'transport': isBle ? 'BLUETOOTH' : 'WIFI',
      'sas': code,
      'firstContact': (pinned == null).toString(),
    });

    return (
      HttpStatus.ok,
      json.encode({
        'status': 'AUTHENTICATED',
        'session_id': sessionId,
        'server_node_id': nodeId,
        'server_identity_pub': _identity.publicKeyBase64,
        'server_ephemeral_pub': serverPub,
        'server_nonce': serverNonce,
        'server_signature': base64.encode(serverSig),
        'expires_in_seconds': sessionTtlMs ~/ 1000,
      })
    );
  }

  Future<(int, String)> _handlePairInit(Map<String, dynamic> body, String clientIp) async {
    final clientNodeId = body['client_node_id'] as String?;
    final clientEphemeralPubBase64 = body['client_ephemeral_pub'] as String?;
    final clientNonceBase64 = body['client_nonce'] as String?;
    final clientIdentityPub = body['client_identity_pub'] as String?;
    if (clientNodeId == null || clientEphemeralPubBase64 == null || clientNonceBase64 == null) {
      return _err(HttpStatus.badRequest,
          'Missing required handshake initialization fields (client_node_id, client_ephemeral_pub, client_nonce)');
    }
    if (_isLockedOut(clientNodeId) || _isLockedOut(clientIp)) {
      return _err(HttpStatus.tooManyRequests, 'Too many failed pairing attempts. Lockout in effect.');
    }
    if (!isPinActive()) {
      return _err(HttpStatus.unauthorized,
          'Pairing authorization window is closed or expired. Request a new PIN on the host device.');
    }
    if (clientIdentityPub != null) {
      List<int> pub;
      try {
        pub = base64.decode(clientIdentityPub);
      } catch (_) {
        pub = const [];
      }
      if (pub.length != 32 || NodeIdentity.nodeIdForPublicKey(pub) != clientNodeId) {
        return _err(HttpStatus.badRequest, 'client_identity_pub does not match client_node_id');
      }
    }
    List<int> clientPubBytes;
    List<int> clientNonceBytes;
    try {
      clientPubBytes = base64.decode(clientEphemeralPubBase64);
      clientNonceBytes = base64.decode(clientNonceBase64);
    } catch (_) {
      return _err(HttpStatus.badRequest, 'Malformed base64 handshake fields');
    }
    if (clientPubBytes.length != 32) {
      return _err(HttpStatus.badRequest, 'Malformed client_ephemeral_pub: must be 32 bytes base64');
    }
    _prunePendingHandshakes();
    if (_pendingHandshakes.length >= maxPendingHandshakes) return _err(HttpStatus.tooManyRequests, 'Too many pending handshakes');

    final serverEphemeral = await _x25519.newKeyPair();
    final serverPub = await serverEphemeral.extractPublicKey();
    final serverNonceBytes = List<int>.generate(32, (_) => Random.secure().nextInt(256));
    final sharedDH = await (await _x25519.sharedSecretKey(
      keyPair: serverEphemeral,
      remotePublicKey: crypto_pkg.SimplePublicKey(clientPubBytes, type: crypto_pkg.KeyPairType.x25519),
    ))
        .extractBytes();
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
      'clientNodeId': clientNodeId,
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
    if (_identity.isInitialized && _nodeIdOverride == null) resp['server_identity_pub'] = _identity.publicKeyBase64;
    return (HttpStatus.ok, json.encode(resp));
  }

  Future<(int, String)> _handlePairConfirm(Map<String, dynamic> body, String clientIp) async {
    final handshakeId = body['handshake_id'] as String?;
    final clientNodeId = body['client_node_id'] as String?;
    final clientProofBase64 = body['client_proof'] as String?;
    if (handshakeId == null || clientNodeId == null || clientProofBase64 == null) {
      return _err(HttpStatus.badRequest, 'Missing required handshake confirmation fields (handshake_id, client_node_id, client_proof)');
    }
    if (_isLockedOut(clientNodeId) || _isLockedOut(clientIp)) {
      return _err(HttpStatus.tooManyRequests, 'Too many failed pairing attempts. Lockout in effect.');
    }
    final pending = _pendingHandshakes[handshakeId];
    if (pending == null || DateTime.now().millisecondsSinceEpoch > (pending['expiresAt'] as int)) {
      _pendingHandshakes.remove(handshakeId);
      return _err(HttpStatus.unauthorized, 'Handshake session expired or invalid. Please re-initiate pairing.');
    }
    if (pending['clientNodeId'] != clientNodeId) {
      _recordFailedAttempt(clientNodeId);
      return _err(HttpStatus.forbidden, 'Forbidden: Client identity does not match handshake initialization');
    }
    final confirmKey = pending['confirmKey'] as List<int>;
    List<int> provided;
    try {
      provided = base64.decode(clientProofBase64);
    } catch (_) {
      provided = const [];
    }
    final clientIdentityPub = pending['clientIdentityPub'] as String?;
    var identityOk = true;
    if (clientIdentityPub != null) {
      final idProof = body['client_identity_proof'] as String?;
      identityOk = idProof != null &&
          timingSafeEquals(base64.decode(idProof), computeIdentityProof(confirmKey, 'CLIENT', handshakeId, clientIdentityPub));
    }
    if (!timingSafeEquals(provided, computeAuthProof(confirmKey, 'CLIENT-PROOF', handshakeId, clientNodeId, nodeId)) || !identityOk) {
      _pendingHandshakes.remove(handshakeId);
      _recordFailedAttempt(clientNodeId);
      _recordFailedAttempt(clientIp);
      return _err(HttpStatus.unauthorized, 'Invalid pairing authorization proof.');
    }
    final sessionId = 'sess_${_uuid.v4()}';
    _activeSessions[sessionId] =
        _newServerSession(sessionId, clientNodeId, pending['sessionKey'] as List<int>, pending['sessionToken'] as String);
    _pendingHandshakes.remove(handshakeId);
    _resetFailedAttempts(clientNodeId);
    _resetFailedAttempts(clientIp);
    cancelPairingCode();
    await _storePeer(
      peerNodeId: clientNodeId,
      address: clientIp.startsWith('ble:') ? null : clientIp,
      port: (body['client_port'] as num?)?.toInt() ?? defaultTacticalMobilePort,
      identityPub: clientIdentityPub,
      medium: 'LAN',
    );
    _incomingConnections.add({'peerNodeId': clientNodeId, 'sas': pending['sas'] as String, 'transport': 'WIFI', 'firstContact': 'true'});
    final resp = <String, dynamic>{
      'status': 'PAIRED',
      'session_id': sessionId,
      'server_proof': base64.encode(computeAuthProof(confirmKey, 'SERVER-PROOF', handshakeId, nodeId, clientNodeId)),
      'server_node_id': nodeId,
      'expires_in_seconds': sessionTtlMs ~/ 1000,
    };
    if (_identity.isInitialized && _nodeIdOverride == null) {
      resp['server_identity_proof'] =
          base64.encode(computeIdentityProof(confirmKey, 'SERVER', handshakeId, _identity.publicKeyBase64));
    }
    return (HttpStatus.ok, json.encode(resp));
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

  Future<(Map<String, dynamic>?, (int, String)?)> _authenticateSession(Map<String, String> h) async {
    final sessionId = h['x-peerscribe-session'];
    final sessionToken = h['x-peerscribe-token'];
    final claimedPeerId = h['x-peerscribe-peer-id'];
    final requestNonce = h['x-peerscribe-nonce'];
    final requestTimestamp = h['x-peerscribe-timestamp'];
    if ([sessionId, sessionToken, claimedPeerId, requestNonce, requestTimestamp].any((v) => v == null || v.isEmpty)) {
      return (null, _err(HttpStatus.unauthorized, 'Unauthorized: Missing mandatory authentication headers'));
    }
    final session = _activeSessions[sessionId];
    if (session == null || DateTime.now().millisecondsSinceEpoch > (session['expiresAt'] as int)) {
      return (null, _err(HttpStatus.unauthorized, 'Unauthorized: Session not found or expired'));
    }
    if (session['peerId'] != claimedPeerId) {
      return (null, _err(HttpStatus.forbidden, 'Forbidden: Claimed peer identity does not match authenticated session binding'));
    }
    if (!timingSafeEquals(utf8.encode(sessionToken!), utf8.encode(session['sessionToken'] as String))) {
      return (null, _err(HttpStatus.unauthorized, 'Unauthorized: Invalid session token'));
    }
    if (await isPeerBlocked(claimedPeerId!)) {
      _activeSessions.remove(sessionId);
      return (null, _err(HttpStatus.forbidden, 'Forbidden: Peer authorization revoked'));
    }
    final reqTime = DateTime.tryParse(requestTimestamp!)?.millisecondsSinceEpoch;
    if (reqTime == null || (DateTime.now().millisecondsSinceEpoch - reqTime).abs() > maxTimestampSkewMs) {
      return (null, _err(HttpStatus.badRequest, 'Bad Request: Request timestamp is invalid or exceeds maximum allowable clock skew (5 min)'));
    }
    final seenNonces = session['seenNonces'] as Set<String>;
    if (seenNonces.contains(requestNonce)) {
      return (null, _err(HttpStatus.conflict, 'Conflict: Replayed request nonce detected'));
    }
    seenNonces.add(requestNonce!);
    if (seenNonces.length > 2000) seenNonces.remove(seenNonces.first);
    return (session, null);
  }

  Future<(int, String)> _handleBundle(Map<String, dynamic> body, Map<String, dynamic> session) async {
    final sessionKey = session['sessionKey'] as List<int>;
    final peerId = session['peerId'] as String;
    final encryptedPayload = body['encrypted_payload'] as Map<String, dynamic>?;
    if (encryptedPayload == null) return _err(HttpStatus.badRequest, 'Encrypted payload required for clinical sync in transit');
    Map<String, dynamic> decrypted;
    try {
      decrypted = (await decryptPayload(encryptedPayload, sessionKey)) as Map<String, dynamic>;
    } catch (_) {
      return _err(HttpStatus.badRequest, 'Decryption or authentication tag verification failed');
    }
    final rawEvents = decrypted['events'] as List? ?? const [];
    if (rawEvents.length > maxEventsPerBundle) {
      return _err(HttpStatus.badRequest, 'Bundle exceeds maximum event limit ($maxEventsPerBundle)');
    }
    final (events, malformed) = SyncManager.parseEvents(rawEvents);
    final ingest = await _syncManager.ingestBundle(_bundleFrom(decrypted, events, fallbackOrigin: peerId),
        authenticatedPeerId: peerId, preRejected: malformed);
    _logRejected(ingest.rejectedEvents);
    if (decrypted['team_keys'] != null) await keyring.merge(decrypted['team_keys']);

    final pageEvents = (body['page_events'] as num?)?.toInt().clamp(1, syncPageEvents) ?? syncPageEvents;
    final pageBytes = (body['page_bytes'] as num?)?.toInt().clamp(10000, syncPageBytes) ?? syncPageBytes;
    final transmitted = session['transmittedOutboxEventIds'] as Set<String>;
    final clientHave = HaveSummary.fromJson(decrypted['have']);
    PeerScribeSyncBundle outBundle;
    bool hasMore;
    Map<String, dynamic> extras = const {};
    if (clientHave != null) {
      // v1.3 peer: send exactly what it lacks (text first) and tell it what we hold. A phone
      // always holds what it wrote itself, so records claiming that author are never sent back.
      bool peerHas(String actor, int seq) => actor == peerId || clientHave.has(actor, seq);
      await _db.acknowledgeHeldByPeer(peerHas);
      final (page, more) =
          await _db.getEventsPeerLacks(peerHas, limit: pageEvents, maxBytes: pageBytes, excludeEventIds: transmitted);
      outBundle = await _syncManager.bundleOf(localNodeId: nodeId, events: page);
      hasMore = more;
      extras = await _extras();
    } else {
      // Older peer (phone 1.2.x / desktop): outbox-based exchange as before.
      outBundle = await _syncManager.createOutboxBundle(
        localNodeId: nodeId,
        maxEvents: pageEvents,
        maxBytes: pageBytes,
        excludeEventIds: transmitted,
        excludeActorId: peerId,
      );
      hasMore = false;
    }
    transmitted.addAll(outBundle.events.map((e) => e.eventId));
    if (clientHave == null) {
      hasMore = (await _db.getOutboxPage(limit: 1, excludeEventIds: transmitted, excludeActorId: peerId)).isNotEmpty;
    }
    await _db.updatePeerFields(peerId, {
      'last_sync_utc': DateTime.now().toUtc().toIso8601String(),
      'last_seen_utc': DateTime.now().toUtc().toIso8601String(),
      'retry_count': 0,
      'next_retry_utc': null,
    });
    return (
      HttpStatus.ok,
      json.encode({
        'status': 'SUCCESS',
        'acknowledged_event_ids': [...ingest.acceptedEventIds, ...ingest.duplicateEventIds],
        'inserted_count': ingest.acceptedEventIds.length,
        'duplicate_count': ingest.duplicateEventIds.length,
        'rejected_count': ingest.rejectedEvents.length,
        'divergences_count': ingest.divergencesFlagged,
        'has_more': hasMore,
        'encrypted_server_bundle': await encryptPayload({...outBundle.toMap(), ...extras}, sessionKey),
      })
    );
  }

  Future<(int, String)> _handleAck(Map<String, dynamic> body, Map<String, dynamic> session) async {
    final ackedIds = (body['acknowledged_event_ids'] as List?)?.whereType<String>().toList() ?? [];
    final transmitted = session['transmittedOutboxEventIds'] as Set<String>;
    final verifiedAcks = ackedIds.where(transmitted.contains).toList();
    if (verifiedAcks.isNotEmpty) {
      await _db.acknowledgeOutboxEvents(verifiedAcks);
      transmitted.removeAll(verifiedAcks);
    }
    return (
      HttpStatus.ok,
      json.encode({'success': true, 'acknowledged': verifiedAcks.length, 'rejected_forged': ackedIds.length - verifiedAcks.length})
    );
  }

  PeerScribeSyncBundle _bundleFrom(Map<String, dynamic> m, List events, {required String fallbackOrigin}) => PeerScribeSyncBundle(
        bundleId: m['bundle_id']?.toString() ?? 'bundle_unknown',
        operationId: m['operation_id']?.toString() ?? 'OP_TACTICAL',
        originNodeId: m['origin_node_id']?.toString() ?? fallbackOrigin,
        priority: m['priority']?.toString() ?? 'CLINICAL_DELTA',
        createdAtUtc: m['created_at_utc']?.toString() ?? DateTime.now().toUtc().toIso8601String(),
        vectorClock: const {},
        events: events.cast(),
      );

  void _logRejected(List<Map<String, dynamic>> rejected) {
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

  /// Quick reachability check of a peer's HTTP server (used to choose Wi-Fi vs Bluetooth).
  Future<bool> isReachable(String address, {Duration timeout = const Duration(milliseconds: 1500)}) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final req = await client.getUrl(Uri.parse('${normalizeAddress(address)}/api/v1/sync/info'));
      final res = await req.close().timeout(timeout);
      await res.drain<void>();
      return res.statusCode == HttpStatus.ok;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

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

  /// Legacy code-based pairing (PeerScribe desktop 1.1.x). Phones connect with [connect].
  Future<Map<String, dynamic>> pairWithPeer(String peerAddress, String pairingPin) =>
      _pairVia(HttpPeerTransport(peerAddress), pairingPin);

  Future<Map<String, dynamic>> _pairVia(PeerTransport t, String pairingPin) async {
    final useIdentity = _identity.isInitialized && _nodeIdOverride == null;
    try {
      final clientEphemeral = await _x25519.newKeyPair();
      final clientPub = await clientEphemeral.extractPublicKey();
      final clientNonceBytes = List<int>.generate(32, (_) => Random.secure().nextInt(256));
      final initData = await t.postJson('/api/v1/sync/pair-init', {
        'client_node_id': nodeId,
        'client_ephemeral_pub': base64.encode(clientPub.bytes),
        'client_nonce': base64.encode(clientNonceBytes),
        if (useIdentity) 'client_identity_pub': _identity.publicKeyBase64,
      });
      final serverNodeId = initData['server_node_id'] as String;
      final handshakeId = initData['handshake_id'] as String;
      final serverIdentityPub = initData['server_identity_pub'] as String?;
      if (serverIdentityPub != null && NodeIdentity.nodeIdForPublicKey(base64.decode(serverIdentityPub)) != serverNodeId) {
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
      final confirmData = await t.postJson('/api/v1/sync/pair-confirm', {
        'handshake_id': handshakeId,
        'client_node_id': nodeId,
        'client_proof': base64.encode(computeAuthProof(confirmKey, 'CLIENT-PROOF', handshakeId, nodeId, serverNodeId)),
        'client_port': _port,
        if (useIdentity)
          'client_identity_proof':
              base64.encode(computeIdentityProof(confirmKey, 'CLIENT', handshakeId, _identity.publicKeyBase64)),
      });
      if (!timingSafeEquals(base64.decode(confirmData['server_proof'] as String),
          computeAuthProof(confirmKey, 'SERVER-PROOF', handshakeId, serverNodeId, nodeId))) {
        throw const HttpException('Peer identity verification failed: Server authentication proof mismatch');
      }
      if (serverIdentityPub != null) {
        final p = confirmData['server_identity_proof'] as String?;
        if (p == null || !timingSafeEquals(base64.decode(p), computeIdentityProof(confirmKey, 'SERVER', handshakeId, serverIdentityPub))) {
          throw const HttpException('Peer identity key was not bound to the pairing code');
        }
      }
      final uri = t is HttpPeerTransport ? Uri.parse(t.baseUrl) : null;
      await _storePeer(
        peerNodeId: serverNodeId,
        address: uri?.host,
        port: uri?.port,
        identityPub: serverIdentityPub,
        medium: 'LAN',
      );
      final creds = {
        'sessionId': confirmData['session_id'],
        'sessionToken': base64.encode(derived['sessionToken'] as List<int>),
        'sessionKey': derived['sessionKey'] as List<int>,
        'serverNodeId': serverNodeId,
        'peerAddress': t.key,
        'pairedAt': DateTime.now().millisecondsSinceEpoch,
        'sas': derived['sas'],
        'identityPinned': serverIdentityPub != null,
      };
      _clientSessions[t.key] = creds;
      return creds;
    } finally {
      t.close();
    }
  }

  /// Connects to a peer without any code: mutual identity proof, pinned on first contact.
  /// Fails if the peer is blocked here, or if it is unknown and auto-connect is off here
  /// (unless the user allowed it).
  Future<Map<String, dynamic>> connect(PeerTransport t, {String? expectedPeerNodeId}) async {
    if (expectedPeerNodeId != null && await isPeerBlocked(expectedPeerNodeId)) throw PeerRevokedException(expectedPeerNodeId);
    if (!_identity.isInitialized) throw StateError('Identity not initialized');
    final eph = await _x25519.newKeyPair();
    final ephB64 = base64.encode((await eph.extractPublicKey()).bytes);
    final nonceB64 = base64.encode(List<int>.generate(32, (_) => Random.secure().nextInt(256)));
    final ts = DateTime.now().toUtc().toIso8601String();
    final target = expectedPeerNodeId ?? '';
    final sig = await _identity.sign(_reauthTranscript('CLIENT', nodeId, target, ephB64, nonceB64, '', '', ts));

    // The signed transcript names the server. When the server is not yet known (first contact
    // over Wi-Fi by address), ask it for its node id first.
    Map<String, dynamic> data;
    String serverNodeId = target;
    if (serverNodeId.isEmpty) {
      final info = t is HttpPeerTransport ? await probePeer(t.baseUrl) : null;
      serverNodeId = info?['nodeId'] as String? ?? '';
      if (serverNodeId.isEmpty) throw const HttpException('Could not identify the peer');
      if (await isPeerBlocked(serverNodeId)) throw PeerRevokedException(serverNodeId);
      return connect(t, expectedPeerNodeId: serverNodeId);
    }
    data = await t.postJson('/api/v1/sync/hello', {
      'client_node_id': nodeId,
      'client_identity_pub': _identity.publicKeyBase64,
      'client_ephemeral_pub': ephB64,
      'client_nonce': nonceB64,
      'timestamp': ts,
      'client_signature': base64.encode(sig),
      'client_port': _port,
    });
    if (data['server_node_id'] != serverNodeId) throw const HttpException('Peer answered with a different identity');

    final local = await _db.getPeer(serverNodeId);
    final pinned = (local != null && local['node_id'] == serverNodeId) ? local['identity_public_key'] as String? : null;
    final presented = data['server_identity_pub'] as String?;
    final pubB64 = pinned ?? presented;
    if (pubB64 == null) throw const HttpException('Peer did not present an identity key');
    if (pinned != null && presented != null && presented != pinned) throw const HttpException('Peer identity key changed');
    final pub = base64.decode(pubB64);
    if (NodeIdentity.nodeIdForPublicKey(pub) != serverNodeId) throw const HttpException('Peer key does not match its node id');
    if (pinned == null && !await _mayAccept(serverNodeId)) {
      throw const HttpException('Auto-connect is off: allow this device first');
    }
    final serverEph = data['server_ephemeral_pub'] as String;
    final serverNonce = data['server_nonce'] as String;
    final ok = await NodeIdentity.verify(
      _reauthTranscript('SERVER', nodeId, serverNodeId, ephB64, nonceB64, serverEph, serverNonce, ts),
      base64.decode(data['server_signature'] as String),
      pub,
    );
    if (!ok) throw const HttpException('Peer failed identity verification');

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
      serverNodeId: serverNodeId,
    );
    final uri = t is HttpPeerTransport ? Uri.parse(t.baseUrl) : null;
    await _storePeer(
      peerNodeId: serverNodeId,
      address: uri?.host,
      port: uri?.port,
      bleAddress: t is BlePeerTransport ? t.address : null,
      identityPub: pubB64,
      medium: t.kind == 'BLUETOOTH' ? 'BLE' : 'LAN',
    );
    final creds = {
      'sessionId': data['session_id'],
      'sessionToken': base64.encode(keys['sessionToken']!),
      'sessionKey': keys['sessionKey']!,
      'serverNodeId': serverNodeId,
      'peerAddress': t.key,
      'pairedAt': DateTime.now().millisecondsSinceEpoch,
      'identityPinned': true,
      'sas': verificationCode(shared, base64.decode(nonceB64), base64.decode(serverNonce)),
      'firstContact': pinned == null,
    };
    _clientSessions[t.key] = creds;
    return creds;
  }

  /// Back-compat alias (v1.2.0).
  Future<Map<String, dynamic>> reauthenticate(String peerAddress, String peerNodeId) =>
      connect(HttpPeerTransport(peerAddress), expectedPeerNodeId: peerNodeId);

  Map<String, String> _authHeaders(Map<String, dynamic> session) => {
        'X-PeerScribe-Session': session['sessionId'] as String,
        'X-PeerScribe-Token': session['sessionToken'] as String,
        'X-PeerScribe-Peer-Id': nodeId,
        'X-PeerScribe-Nonce': base64.encode(List<int>.generate(16, (_) => Random.secure().nextInt(256))),
        'X-PeerScribe-Timestamp': DateTime.now().toUtc().toIso8601String(),
      };

  /// Wi-Fi/hotspot sync by address (no code needed between phones; [pairingPin] only for
  /// legacy desktop peers).
  Future<LanSyncResult> syncWithPeer(String peerAddress, {String? pairingPin, String? expectedPeerNodeId}) {
    return syncVia(HttpPeerTransport(peerAddress), pairingPin: pairingPin, expectedPeerNodeId: expectedPeerNodeId);
  }

  /// Bidirectional, paged sync over any transport.
  Future<LanSyncResult> syncVia(PeerTransport t, {String? pairingPin, String? expectedPeerNodeId}) async {
    LanSyncResult fail(String msg, {String? peer}) => LanSyncResult(
        success: false,
        peerAddress: t.key,
        peerNodeId: peer ?? expectedPeerNodeId,
        transport: t.kind,
        errorMessage: msg,
        timestamp: DateTime.now().toUtc().toIso8601String());

    Map<String, dynamic>? session = _clientSessions[t.key];
    if (session != null && !await isPeerAuthorized(session['serverNodeId'] as String)) {
      _clientSessions.remove(t.key);
      session = null;
    }
    try {
      if (session == null) {
        if (pairingPin != null && pairingPin.isNotEmpty) {
          session = await _pairVia(t is HttpPeerTransport ? HttpPeerTransport(t.baseUrl) : t, pairingPin);
        } else {
          session = await connect(t, expectedPeerNodeId: expectedPeerNodeId);
        }
      }
    } on PeerRevokedException catch (e) {
      return fail(e.toString());
    } catch (e) {
      return fail('Could not connect: ${_friendly(e)}');
    }

    final serverNodeId = session['serverNodeId'] as String;
    if (expectedPeerNodeId != null && serverNodeId != expectedPeerNodeId) {
      _clientSessions.remove(t.key);
      return fail('Peer at ${t.key} is $serverNodeId, expected $expectedPeerNodeId');
    }

    final sessionKey = session['sessionKey'] as List<int>;
    var sent = 0, received = 0, rejectedRemote = 0, divergences = 0;
    final sentIds = <String>{};
    // "Swap what you have": round 0 sends only this phone's summary; the peer answers with what
    // we lack plus its own summary, and every later page carries exactly what the peer lacks.
    // Older peers answer without a summary, and the exchange falls back to the outbox.
    HaveSummary? peerHave;
    var legacy = false;
    try {
      for (var round = 0; round < maxSyncRounds; round++) {
        final PeerScribeSyncBundle bundle;
        if (peerHave != null) {
          final h = peerHave;
          final (page, _) = await _db.getEventsPeerLacks((a, q) => a == serverNodeId || h.has(a, q),
              limit: t.pageEvents, maxBytes: t.pageBytes, excludeEventIds: sentIds);
          bundle = await _syncManager.bundleOf(localNodeId: nodeId, events: page);
        } else if (legacy) {
          bundle = await _syncManager.createOutboxBundle(
            localNodeId: nodeId,
            maxEvents: t.pageEvents,
            maxBytes: t.pageBytes,
            excludeEventIds: sentIds,
            excludeActorId: serverNodeId,
          );
        } else {
          bundle = await _syncManager.bundleOf(localNodeId: nodeId, events: const []);
        }
        final pageIds = bundle.events.map((e) => e.eventId).toList();
        sentIds.addAll(pageIds);

        Map<String, dynamic> resp;
        try {
          resp = await t.postJson(
            '/api/v1/sync/bundle',
            {
              'session_id': session['sessionId'],
              'sender_node_id': nodeId,
              'page_events': t.pageEvents,
              'page_bytes': t.pageBytes,
              'encrypted_payload': await encryptPayload({...bundle.toMap(), ...await _extras()}, sessionKey),
            },
            headers: _authHeaders(session),
            timeout: const Duration(seconds: 30),
          );
        } on HttpException catch (e) {
          await _db.markOutboxAttemptFailed(pageIds, reason: 'HTTP');
          if (e.message.startsWith('HTTP 401') || e.message.startsWith('HTTP 403')) _clientSessions.remove(t.key);
          return LanSyncResult(
            success: false,
            peerAddress: t.key,
            peerNodeId: serverNodeId,
            transport: t.kind,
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
        HaveSummary? theirs;
        if (enc != null) {
          final dec = (await decryptPayload(enc, sessionKey)) as Map<String, dynamic>;
          theirs = HaveSummary.fromJson(dec['have']);
          if (dec['team_keys'] != null) await keyring.merge(dec['team_keys']);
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
              await t.postJson('/api/v1/sync/ack', {'acknowledged_event_ids': clientAcks}, headers: _authHeaders(session));
            } catch (_) {
              // The peer keeps those events queued and offers them again next time.
            }
          }
        }

        final serverHasMore = resp['has_more'] == true;
        if (theirs != null) {
          peerHave = theirs;
          // The peer holds these: delivered.
          await _db.acknowledgeHeldByPeer((a, q) => a == serverNodeId || theirs!.has(a, q));
        } else if (round == 0 && peerHave == null) {
          legacy = true;
        }
        if (round == 0 && peerHave != null) {
          final h = peerHave;
          final (next, _) =
              await _db.getEventsPeerLacks((a, q) => a == serverNodeId || h.has(a, q), limit: 1, excludeEventIds: sentIds);
          if (next.isEmpty && !serverHasMore) break; // both already up to date
          continue;
        }
        if (round == 0 && legacy) continue;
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
        peerAddress: t.key,
        peerNodeId: serverNodeId,
        transport: t.kind,
        eventsSent: sent,
        eventsReceived: received,
        eventsRejected: rejectedRemote,
        divergencesFlagged: divergences,
        timestamp: DateTime.now().toUtc().toIso8601String(),
      );
    } catch (e) {
      _clientSessions.remove(t.key);
      return LanSyncResult(
        success: false,
        peerAddress: t.key,
        peerNodeId: serverNodeId,
        transport: t.kind,
        eventsSent: sent,
        eventsReceived: received,
        errorMessage: 'Sync interrupted: ${_friendly(e)}',
        timestamp: DateTime.now().toUtc().toIso8601String(),
      );
    } finally {
      t.close();
    }
  }

  static String _friendly(Object e) {
    final s = e.toString();
    if (s.contains('Bluetooth request timed out')) return 'no reply over Bluetooth, will retry';
    if (s.contains('SocketException') || s.contains('Connection refused') || s.contains('timed out')) {
      return 'device not reachable';
    }
    final m = RegExp(r'"error":"([^"]+)"').firstMatch(s);
    if (m != null) return m.group(1)!;
    return s.replaceFirst('HttpException: ', '').replaceFirst('BleLinkException: ', '');
  }
}
