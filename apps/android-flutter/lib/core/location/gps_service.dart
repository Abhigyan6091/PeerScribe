import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import '../platform/permissions_service.dart';

class GpsCoordinates {
  final double latitude;
  final double longitude;
  final double? altitude;
  final double accuracyMeters;
  final double? speedMps;
  final String geohash;
  final DateTime timestamp; // time of the fix (from the provider), not of the request
  final String provider;

  GpsCoordinates({
    required this.latitude,
    required this.longitude,
    this.altitude,
    required this.accuracyMeters,
    this.speedMps,
    required this.geohash,
    required this.timestamp,
    this.provider = 'unknown',
  });

  Duration get age => DateTime.now().toUtc().difference(timestamp.toUtc());

  Map<String, dynamic> toPayload() => {
        'latitude': latitude,
        'longitude': longitude,
        if (altitude != null) 'altitude_m': altitude,
        'accuracy_m': accuracyMeters,
        'geohash': geohash,
        'fix_time_utc': timestamp.toUtc().toIso8601String(),
        'provider': provider,
        'source': 'DEVICE_LOCATION',
      };

  Map<String, dynamic> toJson() => {
        'latitude': latitude,
        'longitude': longitude,
        'altitude': altitude,
        'accuracyMeters': accuracyMeters,
        'speedMps': speedMps,
        'geohash': geohash,
        'timestamp': timestamp.toIso8601String(),
      };
}

enum LocationFailure { permissionDenied, providerDisabled, timeout, unavailable }

class LocationResult {
  final GpsCoordinates? fix;
  final LocationFailure? failure;
  const LocationResult.ok(GpsCoordinates this.fix) : failure = null;
  const LocationResult.failed(LocationFailure this.failure) : fix = null;
}

/// Device location via Android LocationManager (native channel).
///
/// PS-023: there is no simulated fallback. If the permission is denied, the provider is off, or
/// no fix arrives in time, the caller receives that failure and nothing is recorded.
class GpsService {
  static final GpsService _instance = GpsService._internal();
  factory GpsService() => _instance;
  GpsService._internal();

  static const MethodChannel _locationChannel = MethodChannel('com.peerscribe.mesh/location');

  GpsCoordinates? _lastCoordinates;
  GpsCoordinates? get lastCoordinates => _lastCoordinates;

  /// Requests one current fix (fresh, or a last-known fix younger than [maxAge]).
  Future<LocationResult> getCurrentFix({
    Duration timeout = const Duration(seconds: 20),
    Duration maxAge = const Duration(minutes: 2),
  }) async {
    if (!Platform.isAndroid) return const LocationResult.failed(LocationFailure.unavailable);
    final perm = await PermissionsService().request(AppCapability.location);
    if (perm != CapabilityState.granted) return const LocationResult.failed(LocationFailure.permissionDenied);
    try {
      final res = await _locationChannel.invokeMethod<Map>('getCurrentLocation', {
        'timeoutMs': timeout.inMilliseconds,
        'maxAgeMs': maxAge.inMilliseconds,
      });
      if (res == null) return const LocationResult.failed(LocationFailure.unavailable);
      final status = res['status']?.toString();
      if (status == 'PROVIDER_DISABLED') return const LocationResult.failed(LocationFailure.providerDisabled);
      if (status == 'PERMISSION_DENIED') return const LocationResult.failed(LocationFailure.permissionDenied);
      if (status == 'TIMEOUT') return const LocationResult.failed(LocationFailure.timeout);
      if (status != 'OK') return const LocationResult.failed(LocationFailure.unavailable);
      final fix = fromNative(Map<String, dynamic>.from(res));
      _lastCoordinates = fix;
      return LocationResult.ok(fix);
    } on MissingPluginException {
      return const LocationResult.failed(LocationFailure.unavailable);
    } catch (_) {
      return const LocationResult.failed(LocationFailure.unavailable);
    }
  }

  static GpsCoordinates fromNative(Map<String, dynamic> m) {
    final lat = (m['latitude'] as num).toDouble();
    final lon = (m['longitude'] as num).toDouble();
    return GpsCoordinates(
      latitude: lat,
      longitude: lon,
      altitude: (m['altitude'] as num?)?.toDouble(),
      accuracyMeters: (m['accuracy'] as num?)?.toDouble() ?? double.nan,
      speedMps: (m['speed'] as num?)?.toDouble(),
      geohash: encodeGeohash(lat, lon),
      timestamp: DateTime.fromMillisecondsSinceEpoch((m['timestamp'] as num).toInt(), isUtc: true),
      provider: m['provider']?.toString() ?? 'unknown',
    );
  }

  /// Standard base32 geohash.
  static String encodeGeohash(double latitude, double longitude, {int precision = 8}) {
    const base32 = '0123456789bcdefghjkmnpqrstuvwxyz';
    double minLat = -90.0, maxLat = 90.0;
    double minLon = -180.0, maxLon = 180.0;
    final result = StringBuffer();
    int bit = 0;
    int ch = 0;
    bool isEven = true;
    while (result.length < precision) {
      if (isEven) {
        final mid = (minLon + maxLon) / 2.0;
        if (longitude >= mid) {
          ch |= (1 << (4 - bit));
          minLon = mid;
        } else {
          maxLon = mid;
        }
      } else {
        final mid = (minLat + maxLat) / 2.0;
        if (latitude >= mid) {
          ch |= (1 << (4 - bit));
          minLat = mid;
        } else {
          maxLat = mid;
        }
      }
      isEven = !isEven;
      if (bit < 4) {
        bit++;
      } else {
        result.write(base32[ch]);
        bit = 0;
        ch = 0;
      }
    }
    return result.toString();
  }
}
