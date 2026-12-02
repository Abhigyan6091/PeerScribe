import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart' as c;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Where the team keys are kept (Android Keystore-backed storage on phones; memory in tests).
abstract class TeamKeyStore {
  Future<String?> read();
  Future<void> write(String value);
}

class SecureTeamKeyStore implements TeamKeyStore {
  static const _alias = 'peerscribe_team_keys_v1';
  final FlutterSecureStorage _storage;
  SecureTeamKeyStore({FlutterSecureStorage? storage})
      : _storage = storage ?? const FlutterSecureStorage(aOptions: AndroidOptions(encryptedSharedPreferences: true));
  @override
  Future<String?> read() => _storage.read(key: _alias);
  @override
  Future<void> write(String value) => _storage.write(key: _alias, value: value);
}

class InMemoryTeamKeyStore implements TeamKeyStore {
  String? _v;
  @override
  Future<String?> read() async => _v;
  @override
  Future<void> write(String value) async => _v = value;
}

/// One team key: 32 random bytes used for AES-256-GCM on the internet gateway.
class TeamKey {
  final List<int> key;
  final int createdMs;
  TeamKey(this.key, this.createdMs);

  /// Public, non-secret id of the key (first 16 hex of SHA-256).
  String get id => c.sha256.convert(key).toString().substring(0, 16);

  /// Relay tag for this team: keyed and non-reversible, so relays cannot tell which team or
  /// operation it is, only that events share a tag.
  String get tag => c.Hmac(c.sha256, key).convert(utf8.encode('peerscribe-team-tag-v1')).toString().substring(0, 32);

  Map<String, dynamic> toJson() => {'k': base64Url.encode(key), 'c': createdMs};
  static TeamKey? fromJson(Object? m) {
    if (m is! Map) return null;
    try {
      final k = base64Url.decode(m['k'] as String);
      final ct = m['c'];
      if (k.length != 32 || ct is! int) return null;
      return TeamKey(k, ct);
    } catch (_) {
      return null;
    }
  }
}

/// The team keys this phone knows.
///
/// * Each phone creates one key on first start, so the gateway works immediately.
/// * Phones exchange their keys inside the encrypted phone-to-phone sync; every phone keeps all
///   of them, so it can read everything the team uploaded under any of them.
/// * Uploads use the OLDEST key known ("current"). Every phone that has met (directly or through
///   others) ends up with the same oldest key, so the whole team converges on one key with no
///   codes. A team member far away joins with a team code from any member (see [teamCode]).
class TeamKeyring {
  static final TeamKeyring _instance = TeamKeyring._internal(SecureTeamKeyStore());
  factory TeamKeyring() => _instance;
  TeamKeyring._internal(this._store);
  TeamKeyring.isolated(TeamKeyStore store) : _store = store;

  TeamKeyStore _store;
  final List<TeamKey> _keys = [];
  bool _loaded = false;
  final _changes = StreamController<void>.broadcast();
  Stream<void> get changes => _changes.stream;

  /// Tests: use [store] instead of secure storage.
  void useStoreForTest(TeamKeyStore store) {
    _store = store;
    _keys.clear();
    _loaded = false;
  }

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final raw = await _store.read();
      if (raw != null) {
        for (final m in (jsonDecode(raw) as List)) {
          final k = TeamKey.fromJson(m);
          if (k != null && !_keys.any((x) => x.id == k.id)) _keys.add(k);
        }
      }
    } catch (_) {}
    if (_keys.isEmpty) {
      final r = Random.secure();
      _keys.add(TeamKey(List<int>.generate(32, (_) => r.nextInt(256)), DateTime.now().millisecondsSinceEpoch));
      await _save();
    }
  }

  Future<void> _save() async {
    try {
      await _store.write(jsonEncode(_keys.map((k) => k.toJson()).toList()));
    } catch (_) {}
  }

  List<TeamKey> get all => List.unmodifiable(_keys);

  /// Key used for uploads: the oldest (ties: smallest id).
  TeamKey get current {
    final sorted = [..._keys]..sort((a, b) => a.createdMs != b.createdMs ? a.createdMs.compareTo(b.createdMs) : a.id.compareTo(b.id));
    return sorted.first;
  }

  TeamKey? byId(String id) => _keys.where((k) => k.id == id).firstOrNull;

  List<Map<String, dynamic>> export() => _keys.map((k) => k.toJson()).toList();

  /// Adds keys learned from another phone (or a team code). Returns true if anything was new.
  Future<bool> merge(Object? list) async {
    await load();
    if (list is! List) return false;
    var added = false;
    for (final m in list.take(32)) {
      final k = TeamKey.fromJson(m);
      if (k != null && !_keys.any((x) => x.id == k.id)) {
        _keys.add(k);
        added = true;
      }
    }
    if (added) {
      await _save();
      _changes.add(null);
    }
    return added;
  }

  /// Code to send to a team member who is far away (e.g. by message): it carries the current key.
  String teamCode() => 'PST1-${base64Url.encode(utf8.encode(jsonEncode(current.toJson()))).replaceAll('=', '')}';

  /// Joins the team of [code]. Returns false if the code is not valid.
  Future<bool> join(String code) async {
    final t = code.trim();
    if (!t.startsWith('PST1-')) return false;
    try {
      var b = t.substring(5);
      while (b.length % 4 != 0) {
        b += '=';
      }
      final k = TeamKey.fromJson(jsonDecode(utf8.decode(base64Url.decode(b))));
      if (k == null) return false;
      await merge([k.toJson()]);
      return true;
    } catch (_) {
      return false;
    }
  }
}
