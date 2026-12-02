import 'package:flutter/material.dart';

import '../core/app_info.dart';
import '../core/identity/node_identity.dart';
import '../core/platform/permissions_service.dart';
import '../core/protocol/event_model.dart';
import '../core/protocol/roles.dart';
import '../core/security/emergency_wipe_service.dart';
import '../core/settings/app_settings.dart';
import '../core/sync/network_controller.dart';
import 'profile_screen.dart';
import 'theme.dart';
import 'widgets/dialogs.dart';
import 'widgets/internet_sync_section.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});
  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final Map<AppCapability, CapabilityState> _perm = {};

  @override
  void initState() {
    super.initState();
    _refreshPermissions();
  }

  Future<void> _refreshPermissions() async {
    for (final c in AppCapability.values) {
      _perm[c] = await PermissionsService().status(c);
    }
    if (mounted) setState(() {});
  }

  Future<void> _request(AppCapability c) async {
    final s = await PermissionsService().request(c);
    if (s == CapabilityState.permanentlyDenied) await PermissionsService().openSettings();
    if (c == AppCapability.nearbyDevices) {
      await NetworkController().stop();
      await NetworkController().applyMode();
    }
    await _refreshPermissions();
  }

  Future<void> _wipe() async {
    // Not disposed on purpose: the dialog route may still read it during its exit animation.
    final includeVault = ValueNotifier<bool>(false);
    final typed = await showDialog<String>(
      context: context,
      builder: (_) => TextPromptDialog(
        title: 'EMERGENCY WIPE',
        message: 'Permanently deletes every casualty record on this phone, the sync queue and all known devices, '
            'and replaces this phone’s identity key. Records not yet synced are lost. This cannot be undone.',
        extra: ValueListenableBuilder<bool>(
          valueListenable: includeVault,
          builder: (_, v, __) => CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            value: v,
            onChanged: (x) => includeVault.value = x ?? false,
            title: const Text('Also delete my personal health profile'),
          ),
        ),
        hint: 'Type WIPE to confirm',
        confirmLabel: 'WIPE NOW',
        confirmColor: TacticalTheme.triageRed,
        fieldKey: const Key('wipe_confirm'),
        confirmKey: const Key('wipe_submit'),
        validator: (v) => v == 'WIPE' ? null : 'Type WIPE in capitals',
      ),
    );
    final go = typed == 'WIPE';
    if (go != true || !mounted) return;
    final report = await EmergencyWipeService().execute(includeVault: includeVault.value);
    await NetworkController().applyMode();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      backgroundColor: report.complete ? TacticalTheme.triageGreen : TacticalTheme.triageRed,
      content: Text(report.complete ? 'Wipe complete.' : 'Wipe incomplete: ${report.failures.join('; ')}'),
    ));
    setState(() {});
  }

  String _permLabel(CapabilityState? s) => switch (s) {
        CapabilityState.granted => 'allowed',
        CapabilityState.denied => 'not allowed',
        CapabilityState.permanentlyDenied => 'blocked (open system settings)',
        CapabilityState.restricted => 'restricted',
        CapabilityState.unavailable => 'unavailable',
        null => '…',
      };

  @override
  Widget build(BuildContext context) {
    final role = AppSettings().role;
    return Scaffold(
      appBar: AppBar(title: const Text('SETTINGS')),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        const Text('RESPONDER ROLE', style: TextStyle(color: TacticalTheme.textSecondary, fontWeight: FontWeight.bold)),
        const Text('Your role is recorded and signed on every entry you make. It controls which actions this device allows.',
            style: TextStyle(color: TacticalTheme.textMuted, fontSize: 12)),
        RadioGroup<ResponderRole>(
          groupValue: role,
          onChanged: (r) async {
            if (r == null) return;
            await AppSettings().setRole(r);
            setState(() {});
          },
          child: Column(children: [
            for (final r in ResponderRole.values) RadioListTile<ResponderRole>(value: r, title: Text(roleLabel(r))),
          ]),
        ),
        const Divider(),
        const Text('PERMISSIONS', style: TextStyle(color: TacticalTheme.textSecondary, fontWeight: FontWeight.bold)),
        for (final c in AppCapability.values)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(switch (c) {
              AppCapability.nearbyDevices => 'Nearby devices (Bluetooth discovery)',
              AppCapability.location => 'Location (record casualty position)',
              AppCapability.microphone => 'Microphone (dictation)',
              AppCapability.camera => 'Camera (wound photos)',
              AppCapability.notifications => 'Notifications (background sync indicator)',
            }),
            subtitle: Text(_permLabel(_perm[c])),
            trailing: _perm[c] == CapabilityState.granted
                ? const Icon(Icons.check_circle, color: TacticalTheme.triageGreen)
                : TextButton(onPressed: () => _request(c), child: const Text('ALLOW')),
          ),
        const Divider(),
        const InternetSyncSection(),
        const Divider(),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.health_and_safety),
          title: const Text('Personal health profile'),
          subtitle: const Text('Encrypted on this device. Shared only when you attach it to a casualty.'),
          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ProfileScreen())),
        ),
        const Divider(),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.delete_forever, color: TacticalTheme.triageRed),
          title: const Text('Emergency wipe', style: TextStyle(color: TacticalTheme.triageRed)),
          subtitle: const Text('Delete all clinical data, pairings and identity on this device'),
          onTap: _wipe,
        ),
        const Divider(),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('About'),
          subtitle: Text('PeerScribe $appVersion\n'
              'Device ${NodeIdentity().isInitialized ? NodeIdentity().fingerprint : '—'}\n$appDisclaimer'),
        ),
      ]),
    );
  }
}
