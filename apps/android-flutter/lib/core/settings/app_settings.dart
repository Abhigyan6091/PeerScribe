import 'package:shared_preferences/shared_preferences.dart';

import '../protocol/event_model.dart';
import '../protocol/roles.dart';

enum DutyMode { field, emergency, dormant }

/// Persisted per-device preferences (role, duty mode).
///
/// The responder role is self-declared on this device and bound to every event it signs.
/// There is no external credential authority in this offline prototype, so a role is an
/// accountable claim (signed, attributable to this device), not a verified qualification.
class AppSettings {
  static final AppSettings _instance = AppSettings._internal();
  factory AppSettings() => _instance;
  AppSettings._internal();

  static const _kRole = 'responder_role_v1';
  static const _kMode = 'duty_mode_v1';
  static const _kAuto = 'auto_connect_v1';
  static const _kNet = 'internet_sync_v1';

  ResponderRole _role = ResponderRole.medicalResponder;
  DutyMode _mode = DutyMode.field;
  bool _autoConnect = true;
  bool _internetSync = true;
  bool _loaded = false;

  /// Internet gateway: when this device has internet, upload the team's records (encrypted) and
  /// download everything the team uploaded. On by default.
  bool get internetSync => _internetSync;

  /// Connect and sync automatically with nearby PeerScribe devices (no pairing codes).
  /// When off, only devices already known or explicitly allowed can connect.
  bool get autoConnect => _autoConnect;

  ResponderRole get role => _role;
  DutyMode get mode => _mode;
  String get wireRoleValue => wireRole(_role);

  Future<void> load() async {
    if (_loaded) return;
    try {
      final p = await SharedPreferences.getInstance();
      _role = roleFromWire(p.getString(_kRole)) ?? ResponderRole.medicalResponder;
      final m = p.getString(_kMode);
      _mode = DutyMode.values.firstWhere((d) => d.name == m, orElse: () => DutyMode.field);
      _autoConnect = p.getBool(_kAuto) ?? true;
      _internetSync = p.getBool(_kNet) ?? true;
    } catch (_) {
      // Host tests without the plugin keep defaults.
    }
    _loaded = true;
  }

  Future<void> setRole(ResponderRole role) async {
    _role = role;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_kRole, wireRole(role));
    } catch (_) {}
  }

  Future<void> setMode(DutyMode mode) async {
    _mode = mode;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_kMode, mode.name);
    } catch (_) {}
  }

  Future<void> setAutoConnect(bool v) async {
    _autoConnect = v;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setBool(_kAuto, v);
    } catch (_) {}
  }

  Future<void> setInternetSync(bool v) async {
    _internetSync = v;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setBool(_kNet, v);
    } catch (_) {}
  }

  /// Test hook: forget cached values.
  void resetForTest(
      {ResponderRole role = ResponderRole.medicalResponder,
      DutyMode mode = DutyMode.field,
      bool autoConnect = true,
      bool internetSync = false}) {
    _role = role;
    _mode = mode;
    _autoConnect = autoConnect;
    _internetSync = internetSync;
    _loaded = true;
  }
}
