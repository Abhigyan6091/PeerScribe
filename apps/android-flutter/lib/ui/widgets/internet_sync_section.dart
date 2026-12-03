import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/gateway/internet_gateway.dart';
import '../../core/settings/app_settings.dart';
import '../theme.dart';
import 'format.dart';

/// One-line internet gateway status, e.g. "Online (2/3 relays) • 40 uploaded • 12 downloaded".
String gatewaySummary(GatewayStatus s) {
  if (!AppSettings().internetSync) return 'Internet sync is off';
  if (AppSettings().mode == DutyMode.dormant) return 'Off in DORMANT mode';
  if (!s.running) return 'Starting…';
  final head = s.online ? 'Online (${s.relaysConnected}/${s.relaysTotal} relays)' : 'No internet: will upload when online';
  return [
    head,
    '${s.uploaded} uploaded',
    '${s.downloaded} downloaded',
    if (s.pending > 0) '${s.pending} waiting',
    if (s.lastDownload != null) 'last received ${formatAge(DateTime.now().difference(s.lastDownload!))}',
  ].join(' • ');
}

/// Settings section: on/off, live status, sync now.
class InternetSyncSection extends StatefulWidget {
  const InternetSyncSection({super.key});
  @override
  State<InternetSyncSection> createState() => _InternetSyncSectionState();
}

class _InternetSyncSectionState extends State<InternetSyncSection> {
  final _gw = InternetGateway();
  StreamSubscription? _sub;

  @override
  void initState() {
    super.initState();
    _sub = _gw.statusStream.listen((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final on = AppSettings().internetSync;
    final s = _gw.status;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Text('INTERNET SYNC (ALL RESPONDERS)', style: TextStyle(color: TacticalTheme.textSecondary, fontWeight: FontWeight.bold)),
      Text(
          'When this phone has internet, every new record goes online at once and is delivered to every PeerScribe '
          'medical responder and coordinator; records from them arrive here live and are passed on to nearby phones. '
          'Full sync every ${InternetGateway.fullSyncInterval.inMinutes} min and whenever the app is opened. '
          'Text goes first, photos after.',
          style: const TextStyle(color: TacticalTheme.textMuted, fontSize: 12)),
      SwitchListTile(
        key: const Key('internet_sync'),
        contentPadding: EdgeInsets.zero,
        value: on,
        title: const Text('Internet sync'),
        subtitle: Text(gatewaySummary(s), key: const Key('internet_status'), style: const TextStyle(fontSize: 12)),
        onChanged: (v) async {
          await AppSettings().setInternetSync(v);
          await _gw.apply();
          if (mounted) setState(() {});
        },
      ),
      if (s.lastError != null && on && !s.online)
        Text('Last relay message: ${s.lastError}', style: const TextStyle(color: TacticalTheme.textMuted, fontSize: 11)),
      if (on)
        OutlinedButton.icon(
          key: const Key('internet_sync_now'),
          icon: const Icon(Icons.cloud_sync, size: 18),
          label: const Text('SYNC WITH INTERNET NOW'),
          onPressed: s.running ? () => _gw.syncNow() : null,
        ),
      const SizedBox(height: 6),
      const Text(
          'Privacy: records are encrypted with a key that every copy of PeerScribe has. People browsing the '
          'internet relays cannot read them, but anyone with the PeerScribe app can. Turn this off for data '
          'that must stay within your own team.',
          key: Key('internet_privacy'),
          style: TextStyle(color: TacticalTheme.triageYellow, fontSize: 11)),
    ]);
  }
}
