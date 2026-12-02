import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart' as cg;

import '../identity/node_identity.dart';
import '../protocol/sync_bundle.dart';
import '../settings/app_settings.dart';
import '../storage/database_helper.dart';
import '../sync/sync_manager.dart';
import 'nostr.dart';
import 'network_key.dart';

/// Snapshot for the Settings / Database Sync screens.
class GatewayStatus {
  final bool running;
  final int relaysConnected;
  final int relaysTotal;
  final int uploaded;
  final int downloaded;
  final int pending;
  final int skippedTooLarge;
  final DateTime? lastUpload;
  final DateTime? lastDownload;
  final DateTime? lastFullSync;
  final String? lastError;
  const GatewayStatus({
    required this.running,
    required this.relaysConnected,
    required this.relaysTotal,
    required this.uploaded,
    required this.downloaded,
    required this.pending,
    required this.skippedTooLarge,
    this.lastUpload,
    this.lastDownload,
    this.lastFullSync,
    this.lastError,
  });
  bool get online => relaysConnected > 0;
}

/// Internet gateway over Nostr relays: the open PeerScribe responder network.
///
/// Any phone that has internet (mobile data or Wi-Fi with internet) automatically:
///  * uploads every record it holds that is not on the internet yet (its own and those it
///    received from nearby phones), text first, photos last (split into parts);
///  * receives, live, every record any PeerScribe phone uploads, and passes them on to nearby
///    phones through the normal phone-to-phone sync.
/// No team codes: every PeerScribe medical responder and coordinator gets every record.
///
/// Triggers: a new record (upload at once), a full sync every 2 minutes, internet coming back
/// (relays retried every 30 s), the app being opened, and "Sync all now".
///
/// Privacy: records are compressed and encrypted with the app-wide [NetworkKey]. That hides them
/// from people browsing the relays, but anyone with the PeerScribe app can read them. Every
/// record keeps its author's Ed25519 signature and is verified again on download.
class InternetGateway {
  static final InternetGateway _instance = InternetGateway._internal();
  factory InternetGateway() => _instance;
  InternetGateway._internal()
      : _db = DatabaseHelper(),
        _sync = SyncManager(),
        relays = defaultRelays;

  /// Independent gateway (own database and keys) for tests.
  InternetGateway.isolated({
    required DatabaseHelper db,
    required NodeIdentity identity,
    required this.relays,
  })  : _db = db,
        _sync = SyncManager.isolated(db: db, identity: identity);

  static const List<String> defaultRelays = ['wss://relay.damus.io', 'wss://nos.lol', 'wss://relay.primal.net'];

  /// Full internet sync (upload anything pending + fetch anything missed).
  static const Duration fullSyncInterval = Duration(minutes: 2);
  /// How often a relay that is down is retried, so internet coming back is noticed quickly.
  static const Duration reconnectInterval = Duration(seconds: 30);
  /// A new record is uploaded this soon after it is stored.
  static const Duration newRecordDelay = Duration(milliseconds: 500);

  final NetworkKey _net = NetworkKey.instance;

  /// Ciphertext characters per relay event (relays commonly accept 64 KB+; this stays well below).
  static const int maxChunkChars = 32000;
  /// Uncompressed size of one batch of text records.
  static const int maxBatchRawBytes = 60000;
  /// Larger records (big photos) are not uploaded; they still travel phone to phone.
  static const int maxParts = 64;

  final DatabaseHelper _db;
  final SyncManager _sync;
  List<String> relays;

  static final cg.AesGcm _aes = cg.AesGcm.with256bits();
  final List<RelayConnection> _conns = [];
  final List<StreamSubscription> _subs = [];
  bool _running = false;
  bool _publishing = false;
  bool _republish = false;
  Timer? _timer;
  Timer? _reconnect;
  Timer? _debounce;
  DateTime? _lastFullSync;
  NostrKey? _key;
  final Set<String> _seen = {};
  final Map<String, Map<int, String>> _parts = {};
  int _uploaded = 0, _downloaded = 0, _skipped = 0, _pending = 0;
  DateTime? _lastUpload, _lastDownload;
  String? _lastError;

  final _status = StreamController<GatewayStatus>.broadcast();
  Stream<GatewayStatus> get statusStream => _status.stream;
  final _received = StreamController<int>.broadcast();
  /// Number of new records each time some arrive from the internet.
  Stream<int> get received => _received.stream;

  bool get isRunning => _running;

  GatewayStatus get status => GatewayStatus(
        running: _running,
        relaysConnected: _conns.where((c) => c.isConnected).length,
        relaysTotal: _conns.length,
        uploaded: _uploaded,
        downloaded: _downloaded,
        pending: _pending,
        skippedTooLarge: _skipped,
        lastUpload: _lastUpload,
        lastDownload: _lastDownload,
        lastFullSync: _lastFullSync,
        lastError: _lastError,
      );

  void _emit() {
    if (!_status.isClosed) _status.add(status);
  }

  /// Starts or stops according to the duty mode and the Internet sync setting.
  Future<void> apply() async {
    if (AppSettings().mode != DutyMode.dormant && AppSettings().internetSync) {
      await start();
    } else {
      await stop();
    }
  }

  Future<void> start() async {
    if (_running) {
      for (final c in _conns) {
        c.kick();
      }
      return;
    }
    _running = true;
    _key = await _loadKey();
    _pending = await _db.getGatewayPendingCount();
    for (final url in relays) {
      final conn = RelayConnection(url, onMessage: _onMessage, onOpen: _onOpen, onStateChanged: _emit);
      _conns.add(conn);
      unawaited(conn.connect());
    }
    // Trigger 1: every new record (created here or received from a nearby phone) goes online
    // at once.
    _subs.add(_db.inserted.listen((_) => _schedulePublish(delay: newRecordDelay)));
    // Trigger 2: full sync every 2 minutes.
    _timer = Timer.periodic(fullSyncInterval, (_) => syncNow());
    // Trigger 3: internet coming back. Relays that are down are retried every 30 s; when one
    // connects, pending records upload and missed records download (see _onOpen).
    _reconnect = Timer.periodic(reconnectInterval, (_) {
      for (final c in _conns) {
        c.kick();
      }
    });
    _emit();
  }

  /// Full internet sync now: reconnect, fetch anything missed, upload anything pending. Also
  /// called when the app is opened and from "Sync all now".
  Future<void> syncNow() async {
    if (!_running) return;
    for (final c in _conns) {
      c.kick();
    }
    for (final c in _conns.where((c) => c.isConnected)) {
      await _subscribe(c);
    }
    _lastFullSync = DateTime.now();
    await publishPending();
    _emit();
  }

  Future<void> stop() async {
    if (!_running) return;
    _running = false;
    _timer?.cancel();
    _reconnect?.cancel();
    _debounce?.cancel();
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    for (final c in _conns) {
      await c.close();
    }
    _conns.clear();
    _emit();
  }

  Future<NostrKey> _loadKey() async {
    final saved = await _db.kvGet('nostr_key');
    if (saved != null) {
      try {
        return NostrKey.fromPrivate(saved);
      } catch (_) {}
    }
    final k = NostrKey.generate();
    await _db.kvSet('nostr_key', k.privateKeyHex);
    return k;
  }

  // ------------------------------------------------------------------ download

  void _onOpen(RelayConnection c) {
    _subscribe(c);
    _schedulePublish(delay: Duration.zero);
  }

  Future<void> _subscribe(RelayConnection c, {bool full = false}) async {
    final since = full ? 0 : max(0, (int.tryParse(await _db.kvGet('gateway_since') ?? '') ?? 0) - 600);
    c.send([
      'REQ',
      'peerscribe',
      {
        'kinds': [peerscribeNostrKind],
        '#t': [_net.tag],
        if (since > 0) 'since': since,
      }
    ]);
  }

  void _onMessage(RelayConnection c, List<dynamic> msg) {
    if (!_running) return;
    switch (msg[0]) {
      case 'EVENT':
        // A bad or late message must never crash the app (e.g. arriving just after DORMANT).
        if (msg.length >= 3) unawaited(_handleEvent(NostrEvent.fromJson(msg[2])).catchError((_) {}));
      case 'NOTICE':
      case 'CLOSED':
        _lastError = '${c.url}: ${msg.last}';
        _emit();
    }
  }

  Future<void> _handleEvent(NostrEvent? e) async {
    if (!_running || e == null || e.kind != peerscribeNostrKind || !_seen.add(e.id)) return;
    if (_seen.length > 20000) _seen.clear();
    final since = int.tryParse(await _db.kvGet('gateway_since') ?? '') ?? 0;
    if (e.createdAt > since) await _db.kvSet('gateway_since', '${e.createdAt}');
    if (e.pubkey == _key?.publicKeyHex) return; // our own upload
    final tag = e.tag('t');
    if (tag != _net.tag) return;
    Map<String, dynamic> env;
    try {
      env = jsonDecode(e.content) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    String cipher;
    final g = env['g'] as String?;
    if (g != null) {
      final i = env['i'], of = env['of'];
      if (i is! int || of is! int || of < 1 || of > maxParts || i < 0 || i >= of) return;
      final parts = _parts[g] ??= {};
      parts[i] = env['c'] as String? ?? '';
      if (parts.length < of) return;
      _parts.remove(g);
      cipher = [for (var j = 0; j < of; j++) parts[j] ?? ''].join();
    } else {
      cipher = env['c'] as String? ?? '';
    }
    if (env['k'] != _net.id) return; // not a PeerScribe network upload
    Map<String, dynamic> payload;
    try {
      payload = await _decrypt(env['n'] as String, cipher);
    } catch (_) {
      return; // tampered or not ours
    }
    final rawEvents = payload['events'] as List? ?? const [];
    if (rawEvents.isEmpty) return;
    final (events, malformed) = SyncManager.parseEvents(rawEvents);
    final r = await _sync.ingestBundle(
      PeerScribeSyncBundle(
        bundleId: 'internet_${e.id.substring(0, 16)}',
        operationId: 'OP_TACTICAL',
        originNodeId: 'internet-gateway',
        priority: 'CLINICAL_DELTA',
        createdAtUtc: DateTime.now().toUtc().toIso8601String(),
        vectorClock: const {},
        events: events,
      ),
      // Every record must carry a valid signature of its author (no "authenticated peer").
      authenticatedPeerId: 'internet-gateway',
      preRejected: malformed,
    );
    await _db.markGatewaySent([...r.acceptedEventIds, ...r.duplicateEventIds]);
    if (r.acceptedEventIds.isNotEmpty) {
      _downloaded += r.acceptedEventIds.length;
      _lastDownload = DateTime.now();
      _received.add(r.acceptedEventIds.length);
    }
    _pending = await _db.getGatewayPendingCount();
    _emit();
  }

  // ------------------------------------------------------------------ upload

  void _schedulePublish({Duration delay = const Duration(seconds: 2)}) {
    if (!_running) return;
    _debounce?.cancel();
    _debounce = Timer(delay, () => unawaited(publishPending()));
  }

  /// Uploads everything not yet on the internet, text first. Public for tests.
  Future<void> publishPending() async {
    if (!_running) return;
    if (_publishing) {
      _republish = true;
      return;
    }
    if (!_conns.any((c) => c.isConnected)) return;
    _publishing = true;
    try {
      while (_running) {
        final pending = await _db.getGatewayPending(limit: 200);
        if (pending.isEmpty) break;
        final batch = <Map<String, dynamic>>[];
        final ids = <String>[];
        var bytes = 0;
        for (final e in pending) {
          final m = e.toMap();
          final size = utf8.encode(jsonEncode(m)).length;
          if (batch.isNotEmpty && bytes + size > maxBatchRawBytes) break;
          batch.add(m);
          ids.add(e.eventId);
          bytes += size;
          if (bytes > maxBatchRawBytes) break; // a single large record (photo) goes alone
        }
        final result = await _publishEnvelope({'events': batch});
        if (result == _Publish.tooLarge) {
          _skipped += ids.length;
          await _db.markGatewaySent(ids); // kept on phones; not uploaded
        } else if (result == _Publish.ok) {
          await _db.markGatewaySent(ids);
          _uploaded += ids.length;
          _lastUpload = DateTime.now();
        } else {
          break; // no relay accepted: try again on the next tick
        }
        _pending = await _db.getGatewayPendingCount();
        _emit();
      }
    } catch (_) {
      // Stopped mid-upload (DORMANT / wipe): the remaining records upload next time.
    } finally {
      _publishing = false;
      if (_running) {
        try {
          _pending = await _db.getGatewayPendingCount();
        } catch (_) {}
      }
      _emit();
      if (_republish) {
        _republish = false;
        _schedulePublish(delay: Duration.zero);
      }
    }
  }

  Future<_Publish> _publishEnvelope(Map<String, dynamic> payload) async {
    final k = _net;
    final (nonce, cipher) = await _encrypt(payload);
    if (cipher.length <= maxChunkChars) {
      final ev = NostrEvent.sign(_key!, kind: peerscribeNostrKind, tags: [
        ['d', randomHex(12)],
        ['t', k.tag],
      ], content: jsonEncode({'v': 1, 'k': k.id, 'n': nonce, 'c': cipher}));
      return await _toRelays(ev) ? _Publish.ok : _Publish.failed;
    }
    final n = (cipher.length / maxChunkChars).ceil();
    if (n > maxParts) return _Publish.tooLarge;
    final g = randomHex(8);
    for (var i = 0; i < n; i++) {
      final part = cipher.substring(i * maxChunkChars, min(cipher.length, (i + 1) * maxChunkChars));
      final ev = NostrEvent.sign(_key!, kind: peerscribeNostrKind, tags: [
        ['d', '$g:$i'],
        ['t', k.tag],
      ], content: jsonEncode({'v': 1, 'k': k.id, 'n': nonce, 'g': g, 'i': i, 'of': n, 'c': part}));
      if (!await _toRelays(ev)) return _Publish.failed;
      await Future<void>.delayed(const Duration(milliseconds: 150)); // be gentle with relays
    }
    return _Publish.ok;
  }

  Future<bool> _toRelays(NostrEvent ev) async {
    final live = _conns.where((c) => c.isConnected).toList();
    if (live.isEmpty) return false;
    final results = await Future.wait(live.map((c) => c.publish(ev)));
    final ok = results.any((r) => r.$1);
    if (!ok) _lastError = results.map((r) => r.$2).where((m) => m.isNotEmpty).join('; ');
    return ok;
  }

  // ------------------------------------------------------------------ crypto

  Future<(String, String)> _encrypt(Map<String, dynamic> payload) async {
    final plain = gzip.encode(utf8.encode(jsonEncode(payload)));
    final nonce = _aes.newNonce();
    final box = await _aes.encrypt(plain, secretKey: cg.SecretKey(_net.key), nonce: nonce);
    return (base64.encode(nonce), base64.encode([...box.cipherText, ...box.mac.bytes]));
  }

  Future<Map<String, dynamic>> _decrypt(String nonceB64, String cipherB64) async {
    final all = base64.decode(cipherB64);
    if (all.length < 16) throw const FormatException('short');
    final box = cg.SecretBox(all.sublist(0, all.length - 16),
        nonce: base64.decode(nonceB64), mac: cg.Mac(all.sublist(all.length - 16)));
    final plain = await _aes.decrypt(box, secretKey: cg.SecretKey(_net.key));
    return jsonDecode(utf8.decode(gzip.decode(plain))) as Map<String, dynamic>;
  }
}

enum _Publish { ok, failed, tooLarge }
