import 'dart:io';

import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

/// Capabilities the app asks for, each requested only when the user uses the feature (PS-014).
enum AppCapability { nearbyDevices, location, microphone, camera, notifications }

enum CapabilityState { granted, denied, permanentlyDenied, restricted, unavailable }

class PermissionsService {
  static final PermissionsService _instance = PermissionsService._internal();
  factory PermissionsService() => _instance;
  PermissionsService._internal();

  List<Permission> _permissionsFor(AppCapability c) {
    switch (c) {
      case AppCapability.nearbyDevices:
        // Android 12+: BLUETOOTH_SCAN/ADVERTISE/CONNECT. Android <= 11: BLE scanning needs location.
        return [Permission.bluetoothScan, Permission.bluetoothAdvertise, Permission.bluetoothConnect, Permission.locationWhenInUse];
      case AppCapability.location:
        return [Permission.locationWhenInUse];
      case AppCapability.microphone:
        return [Permission.microphone];
      case AppCapability.camera:
        return [Permission.camera];
      case AppCapability.notifications:
        return [Permission.notification];
    }
  }

  CapabilityState _combine(Iterable<PermissionStatus> statuses) {
    final list = statuses.toList();
    if (list.isEmpty) return CapabilityState.unavailable;
    if (list.every((s) => s.isGranted || s.isLimited)) return CapabilityState.granted;
    if (list.any((s) => s.isPermanentlyDenied)) return CapabilityState.permanentlyDenied;
    if (list.any((s) => s.isRestricted)) return CapabilityState.restricted;
    return CapabilityState.denied;
  }

  static const MethodChannel _net = MethodChannel('com.peerscribe.mesh/net');
  int? _sdkInt;

  Future<int> _androidSdk() async {
    if (_sdkInt != null) return _sdkInt!;
    try {
      _sdkInt = await _net.invokeMethod<int>('getSdkInt') ?? 0;
    } catch (_) {
      _sdkInt = 0;
    }
    return _sdkInt!;
  }

  /// Android 12+ (API 31): BLUETOOTH_SCAN/ADVERTISE/CONNECT, declared neverForLocation, so no
  /// location permission is needed. Android 11 and lower: BLE scanning requires location.
  Future<List<Permission>> _effective(AppCapability c) async {
    if (c != AppCapability.nearbyDevices || !Platform.isAndroid) return _permissionsFor(c);
    final sdk = await _androidSdk();
    if (sdk >= 31) return [Permission.bluetoothScan, Permission.bluetoothAdvertise, Permission.bluetoothConnect];
    return [Permission.locationWhenInUse];
  }

  /// Desktop (the same app on a laptop): microphone/camera are handled by the OS; Bluetooth,
  /// location and notifications are phone-only features.
  bool get _isDesktop => Platform.isWindows || Platform.isLinux || Platform.isMacOS;
  CapabilityState _desktopState(AppCapability c) =>
      (c == AppCapability.microphone || c == AppCapability.camera) ? CapabilityState.granted : CapabilityState.unavailable;

  Future<CapabilityState> status(AppCapability c) async {
    if (_isDesktop) return _desktopState(c);
    try {
      final perms = await _effective(c);
      return _combine(await Future.wait(perms.map((p) => p.status)));
    } catch (_) {
      return CapabilityState.unavailable;
    }
  }

  Future<CapabilityState> request(AppCapability c) async {
    if (_isDesktop) return _desktopState(c);
    try {
      final perms = await _effective(c);
      final res = await perms.request();
      return _combine(res.values);
    } catch (_) {
      return CapabilityState.unavailable;
    }
  }

  Future<bool> openSettings() async {
    try {
      return await openAppSettings();
    } catch (_) {
      return false;
    }
  }
}
