import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/gateway/internet_gateway.dart';
import '../../core/settings/app_settings.dart';
import '../theme.dart';
import 'dialogs.dart';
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

/// Settings section: on/off, live status, team code to share, join with a code.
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
    _gw.keyring.load().then((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Future<void> _join() async {
    final code = await showDialog<String>(
      context: context,
      builder: (_) => TextPromptDialog(
        title: 'JOIN TEAM',
        message: 'Paste the team code a member of your medical team sent you. '
            'Phones that meet nearby share it automatically; this is only for members far away.',
        hint: 'PST1-…',
        confirmLabel: 'JOIN',
        fieldKey: const Key('team_code_field'),
        confirmKey: const Key('team_code_join'),
        validator: (v) => v.trim().startsWith('PST1-') ? null : 'Not a PeerScribe team code',
      ),
    );
    if (code == null || !mounted) return;
    final ok = await _gw.keyring.join(code);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      backgroundColor: ok ? TacticalTheme.triageGreen : TacticalTheme.triageRed,
      content: Text(ok ? 'Joined. Team records will download over the internet.' : 'That code is not valid.'),
    ));
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final on = AppSettings().internetSync;
    final s = _gw.status;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Text('INTERNET SYNC (MEDICAL TEAM)', style: TextStyle(color: TacticalTheme.textSecondary, fontWeight: FontWeight.bold)),
      const Text(
          'When this phone has internet it uploads the team’s records (encrypted) and downloads everything the '
          'team uploaded, then passes it on to nearby phones. Text goes first, photos after.',
          style: TextStyle(color: TacticalTheme.textMuted, fontSize: 12)),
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
      Wrap(spacing: 8, children: [
        OutlinedButton.icon(
          key: const Key('copy_team_code'),
          icon: const Icon(Icons.share, size: 18),
          label: const Text('COPY TEAM CODE'),
          onPressed: () async {
            await _gw.keyring.load();
            await Clipboard.setData(ClipboardData(text: _gw.keyring.teamCode()));
            if (!context.mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                content: Text('Team code copied. Send it only to members of your medical team who are far away.')));
          },
        ),
        OutlinedButton.icon(
          key: const Key('join_team'),
          icon: const Icon(Icons.group_add, size: 18),
          label: const Text('JOIN TEAM'),
          onPressed: _join,
        ),
      ]),
    ]);
  }
}
