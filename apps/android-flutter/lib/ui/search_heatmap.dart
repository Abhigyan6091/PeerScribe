import 'dart:math';

import 'package:flutter/material.dart';

import '../core/clinical/patient_projection.dart';
import '../core/location/particle_filter_service.dart';
import 'theme.dart';
import 'widgets/format.dart';

/// Search-area estimate for one casualty, computed from the patient's last real recorded
/// location (PS-022). With no recorded location, an empty state is shown — never a default
/// position.
class SearchHeatmapView extends StatelessWidget {
  final ProjectedPatient patient;
  const SearchHeatmapView({super.key, required this.patient});

  @override
  Widget build(BuildContext context) {
    final locs = patient.locations.where((l) => l['latitude'] is num && l['longitude'] is num).toList();
    return Scaffold(
      appBar: AppBar(title: Text('SEARCH AREA: ${patient.ephemeralId}')),
      body: locs.isEmpty ? const _NoLocation() : _Estimate(location: locs.last),
    );
  }
}

class _NoLocation extends StatelessWidget {
  const _NoLocation();
  @override
  Widget build(BuildContext context) => const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(Icons.location_off, size: 48, color: TacticalTheme.textMuted),
            SizedBox(height: 12),
            Text('No location recorded for this casualty.',
                style: TextStyle(color: TacticalTheme.textPrimary, fontWeight: FontWeight.bold)),
            SizedBox(height: 6),
            Text('Use "Record location" on the casualty screen while next to the patient.',
                textAlign: TextAlign.center, style: TextStyle(color: TacticalTheme.textSecondary)),
          ]),
        ),
      );
}

class _Estimate extends StatelessWidget {
  final Map<String, dynamic> location;
  const _Estimate({required this.location});

  @override
  Widget build(BuildContext context) {
    final lat = (location['latitude'] as num).toDouble();
    final lon = (location['longitude'] as num).toDouble();
    final acc = (location['accuracy_m'] as num?)?.toDouble() ?? double.nan;
    final fixTime = DateTime.tryParse(location['fix_time_utc']?.toString() ?? '') ??
        DateTime.tryParse(location['timestamp']?.toString() ?? '') ??
        DateTime.now().toUtc();
    final elapsed = DateTime.now().toUtc().difference(fixTime.toUtc());
    final est = ParticleFilterService().estimateFromLastKnown(
      latitude: lat,
      longitude: lon,
      accuracyMeters: acc,
      elapsed: elapsed,
    );

    return ListView(padding: const EdgeInsets.all(16), children: [
      Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: TacticalTheme.triageYellow.withValues(alpha: 0.12),
          border: Border.all(color: TacticalTheme.triageYellow),
          borderRadius: BorderRadius.circular(6),
        ),
        child: const Text(
          'Research estimate. Assumes an injured person moving 0.2–1.0 m/s in random directions from the last fix. '
          'Use as a search aid only.',
          style: TextStyle(color: TacticalTheme.triageYellow, fontSize: 12),
        ),
      ),
      const SizedBox(height: 12),
      _row('Last fix', '${lat.toStringAsFixed(5)}, ${lon.toStringAsFixed(5)}'),
      _row('Geohash', location['geohash']?.toString() ?? '—'),
      _row('Fix accuracy', acc.isFinite ? '± ${acc.toStringAsFixed(0)} m' : 'unknown'),
      _row('Fix age', formatAge(elapsed)),
      _row('Recorded by', shortNodeId(location['actor_id']?.toString())),
      if (elapsed > ParticleFilterService.maxPropagation)
        const Padding(
          padding: EdgeInsets.only(top: 6),
          child: Text('Fix older than 6 h: estimate capped at 6 h of movement.',
              style: TextStyle(color: TacticalTheme.triageRed, fontSize: 12)),
        ),
      const SizedBox(height: 16),
      AspectRatio(
        aspectRatio: 1,
        child: Container(
          decoration: BoxDecoration(
            color: TacticalTheme.surface,
            border: Border.all(color: TacticalTheme.border),
            borderRadius: BorderRadius.circular(8),
          ),
          child: CustomPaint(painter: _ContourPainter(est, lat, lon)),
        ),
      ),
      const SizedBox(height: 12),
      _row('50 % probability radius', '${est.radius50PercentMeters.toStringAsFixed(0)} m'),
      _row('75 % probability radius', '${est.radius75PercentMeters.toStringAsFixed(0)} m'),
      _row('90 % probability radius', '${est.radius90PercentMeters.toStringAsFixed(0)} m'),
    ]);
  }

  Widget _row(String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(children: [
          Expanded(child: Text(k, style: const TextStyle(color: TacticalTheme.textSecondary, fontSize: 13))),
          Flexible(child: Text(v, textAlign: TextAlign.right, style: const TextStyle(color: TacticalTheme.textPrimary, fontSize: 13))),
        ]),
      );
}

class _ContourPainter extends CustomPainter {
  final SearchAreaEstimates est;
  final double lkpLat;
  final double lkpLon;
  _ContourPainter(this.est, this.lkpLat, this.lkpLon);

  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    final maxR = max(est.radius90PercentMeters, 10.0) * 1.15;
    final scale = (size.shortestSide / 2) / maxR; // px per metre
    const mPerDegLat = 111320.0;
    final mPerDegLon = 111320.0 * cos(lkpLat * pi / 180);

    Offset toPx(double lat, double lon) =>
        c + Offset((lon - est.centerLon) * mPerDegLon * scale, -(lat - est.centerLat) * mPerDegLat * scale);

    final dot = Paint()..color = TacticalTheme.primary.withValues(alpha: 0.35);
    for (final p in est.sampleParticles) {
      canvas.drawCircle(toPx((p['lat'] as num).toDouble(), (p['lon'] as num).toDouble()), 1.6, dot);
    }
    for (final (r, color) in [
      (est.radius90PercentMeters, TacticalTheme.triageYellow),
      (est.radius75PercentMeters, TacticalTheme.triageYellow),
      (est.radius50PercentMeters, TacticalTheme.triageRed),
    ]) {
      canvas.drawCircle(c, r * scale, Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..color = color);
    }
    canvas.drawCircle(toPx(lkpLat, lkpLon), 4, Paint()..color = Colors.white);
  }

  @override
  bool shouldRepaint(covariant _ContourPainter old) => old.est != est;
}
