import 'package:flutter/material.dart';

import '../core/storage/personal_vault_store.dart';
import 'theme.dart';

/// Personal health profile (PS-020): stored AES-256-GCM encrypted with a key held in the
/// Android Keystore-backed secure storage. Never synced unless explicitly attached.
class ProfileScreen extends StatefulWidget {
  const ProfileScreen({super.key});
  @override
  State<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends State<ProfileScreen> {
  final _blood = TextEditingController();
  final _allergies = TextEditingController();
  final _conditions = TextEditingController();
  final _contactName = TextEditingController();
  final _contactPhone = TextEditingController();
  bool _loading = true;
  String? _error;

  static const bloodGroups = ['A+', 'A-', 'B+', 'B-', 'AB+', 'AB-', 'O+', 'O-'];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final c in [_blood, _allergies, _conditions, _contactName, _contactPhone]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final p = await PersonalVaultStore().getProfile();
      _blood.text = p['blood_group']?.toString() ?? '';
      _allergies.text = ((p['allergies'] as List?) ?? []).join(', ');
      _conditions.text = ((p['critical_conditions'] as List?) ?? []).join(', ');
      final contacts = (p['emergency_contacts'] as List?) ?? [];
      if (contacts.isNotEmpty && contacts.first is Map) {
        _contactName.text = (contacts.first as Map)['name']?.toString() ?? '';
        _contactPhone.text = (contacts.first as Map)['phone']?.toString() ?? '';
      }
    } on VaultSecurityException catch (e) {
      _error = 'Vault unavailable: ${e.message}';
    } catch (e) {
      _error = 'Vault unavailable (${e.runtimeType})';
    }
    if (mounted) setState(() => _loading = false);
  }

  List<String> _split(String s) => s.split(',').map((x) => x.trim()).where((x) => x.isNotEmpty).toList();

  Future<void> _save() async {
    final bg = _blood.text.trim().toUpperCase();
    if (bg.isNotEmpty && !bloodGroups.contains(bg)) {
      setState(() => _error = 'Blood group must be one of ${bloodGroups.join(', ')}');
      return;
    }
    try {
      await PersonalVaultStore().saveProfile({
        'blood_group': bg.isEmpty ? null : bg,
        'allergies': _split(_allergies.text),
        'critical_conditions': _split(_conditions.text),
        'emergency_contacts': _contactName.text.trim().isEmpty
            ? []
            : [
                {'name': _contactName.text.trim(), 'phone': _contactPhone.text.trim()}
              ],
      });
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Profile saved (encrypted).')));
      Navigator.pop(context);
    } catch (e) {
      setState(() => _error = 'Not saved: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('PERSONAL HEALTH PROFILE')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(padding: const EdgeInsets.all(16), children: [
              const Text('Stored encrypted on this phone only. It is attached to a casualty record only when you choose '
                  '"VAULT" on that casualty; emergency contacts are never included in that attachment.',
                  style: TextStyle(color: TacticalTheme.textSecondary, fontSize: 12)),
              TextField(controller: _blood, decoration: const InputDecoration(labelText: 'Blood group (e.g. O+)')),
              TextField(controller: _allergies, decoration: const InputDecoration(labelText: 'Allergies (comma separated)')),
              TextField(controller: _conditions, decoration: const InputDecoration(labelText: 'Critical conditions (comma separated)')),
              TextField(controller: _contactName, decoration: const InputDecoration(labelText: 'Emergency contact name')),
              TextField(
                controller: _contactPhone,
                keyboardType: TextInputType.phone,
                decoration: const InputDecoration(labelText: 'Emergency contact phone'),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(_error!, style: const TextStyle(color: TacticalTheme.triageRed)),
                ),
              const SizedBox(height: 16),
              ElevatedButton(onPressed: _save, child: const Text('SAVE PROFILE')),
            ]),
    );
  }
}
