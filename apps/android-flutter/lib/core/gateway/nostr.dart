import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:bip340/bip340.dart' as bip340;
import 'package:crypto/crypto.dart' as c;

/// Minimal Nostr (NIP-01) support: signed events and one relay connection.

/// NIP-78 "arbitrary custom app data": addressable events that relays store. Each upload has its
/// own "d" tag, so nothing replaces anything else.
const int peerscribeNostrKind = 30078;

String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

String randomHex(int bytes) {
  final r = Random.secure();
  return _hex(List<int>.generate(bytes, (_) => r.nextInt(256)));
}

/// A device's Nostr signing key (secp256k1). Separate from the PeerScribe Ed25519 identity:
/// relays only see this random key, never the medical identity.
class NostrKey {
  final String privateKeyHex;
  final String publicKeyHex;
  NostrKey._(this.privateKeyHex, this.publicKeyHex);

  factory NostrKey.fromPrivate(String hex) => NostrKey._(hex, bip340.getPublicKey(hex));

  factory NostrKey.generate() {
    while (true) {
      final k = randomHex(32);
      try {
        return NostrKey.fromPrivate(k);
      } catch (_) {
        // out-of-range scalar (probability ~2^-128): draw again
      }
    }
  }
}

class NostrEvent {
  final String id;
  final String pubkey;
  final int createdAt;
  final int kind;
  final List<List<String>> tags;
  final String content;
  final String sig;
  NostrEvent(this.id, this.pubkey, this.createdAt, this.kind, this.tags, this.content, this.sig);

  static String computeId(String pubkey, int createdAt, int kind, List<List<String>> tags, String content) =>
      c.sha256.convert(utf8.encode(jsonEncode([0, pubkey, createdAt, kind, tags, content]))).toString();

  factory NostrEvent.sign(NostrKey key, {required int kind, required List<List<String>> tags, required String content}) {
    final createdAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final id = computeId(key.publicKeyHex, createdAt, kind, tags, content);
    final sig = bip340.sign(key.privateKeyHex, id, randomHex(32));
    return NostrEvent(id, key.publicKeyHex, createdAt, kind, tags, content, sig);
  }

  Map<String, dynamic> toJson() =>
      {'id': id, 'pubkey': pubkey, 'created_at': createdAt, 'kind': kind, 'tags': tags, 'content': content, 'sig': sig};

  static NostrEvent? fromJson(Object? m) {
    if (m is! Map) return null;
    try {
      return NostrEvent(
        m['id'] as String,
        m['pubkey'] as String,
        m['created_at'] as int,
        m['kind'] as int,
        [for (final t in m['tags'] as List) [for (final x in t as List) x.toString()]],
        m['content'] as String,
        m['sig'] as String,
      );
    } catch (_) {
      return null;
    }
  }

  /// Id matches the content and the signature is valid.
  bool verify() {
    try {
      return computeId(pubkey, createdAt, kind, tags, content) == id && bip340.verify(pubkey, id, sig);
    } catch (_) {
      return false;
    }
  }

  String? tag(String name) => tags.where((t) => t.length > 1 && t[0] == name).map((t) => t[1]).firstOrNull;
}

/// One WebSocket connection to a relay, reconnecting with back-off.
class RelayConnection {
  final String url;
  final void Function(RelayConnection relay, List<dynamic> message) onMessage;
  final void Function(RelayConnection relay) onOpen;
  final void Function()? onStateChanged;
  RelayConnection(this.url, {required this.onMessage, required this.onOpen, this.onStateChanged});

  WebSocket? _ws;
  bool _closed = false;
  bool _connecting = false;
  int _failures = 0;
  Timer? _retry;
  String? lastError;
  final Map<String, Completer<(bool, String)>> _pendingOk = {};

  bool get isConnected => _ws != null && _ws!.readyState == WebSocket.open;

  Future<void> connect() async {
    if (_closed || _connecting || isConnected) return;
    _connecting = true;
    try {
      final ws = await WebSocket.connect(url).timeout(const Duration(seconds: 10));
      ws.pingInterval = const Duration(seconds: 30);
      _ws = ws;
      _failures = 0;
      lastError = null;
      ws.listen((data) {
        try {
          final msg = jsonDecode(data as String);
          if (msg is! List || msg.isEmpty) return;
          if (msg[0] == 'OK' && msg.length >= 3) {
            _pendingOk.remove(msg[1])?.complete((msg[2] == true, msg.length > 3 ? '${msg[3]}' : ''));
          }
          onMessage(this, msg);
        } catch (_) {}
      }, onDone: _dropped, onError: (_) => _dropped(), cancelOnError: true);
      onStateChanged?.call();
      onOpen(this);
    } catch (e) {
      lastError = e is TimeoutException ? 'timeout' : e.toString().split('\n').first;
      _scheduleRetry();
    } finally {
      _connecting = false;
    }
  }

  void _dropped() {
    _ws = null;
    for (final p in _pendingOk.values) {
      if (!p.isCompleted) p.complete((false, 'connection lost'));
    }
    _pendingOk.clear();
    onStateChanged?.call();
    _scheduleRetry();
  }

  void _scheduleRetry() {
    if (_closed) return;
    _failures++;
    final secs = min(300, 5 * pow(2, min(_failures - 1, 6)).toInt());
    _retry?.cancel();
    _retry = Timer(Duration(seconds: secs), connect);
    onStateChanged?.call();
  }

  /// Reconnect now (e.g. the phone just got internet).
  void kick() {
    if (_closed || isConnected || _connecting) return;
    _retry?.cancel();
    _failures = 0;
    connect();
  }

  void send(List<dynamic> message) {
    try {
      _ws?.add(jsonEncode(message));
    } catch (_) {}
  }

  /// Publishes [e] and waits for the relay's OK. Returns (accepted, message).
  Future<(bool, String)> publish(NostrEvent e, {Duration timeout = const Duration(seconds: 12)}) {
    if (!isConnected) return Future.value((false, 'not connected'));
    final done = Completer<(bool, String)>();
    _pendingOk[e.id] = done;
    send(['EVENT', e.toJson()]);
    return done.future.timeout(timeout, onTimeout: () {
      _pendingOk.remove(e.id);
      return (false, 'no answer');
    });
  }

  Future<void> close() async {
    _closed = true;
    _retry?.cancel();
    final ws = _ws;
    _ws = null;
    try {
      await ws?.close();
    } catch (_) {}
  }
}
