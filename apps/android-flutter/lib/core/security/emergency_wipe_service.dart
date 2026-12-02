import '../identity/node_identity.dart';
import '../storage/database_helper.dart';
import '../storage/personal_vault_store.dart';
import '../sync/lan_sync_service.dart';
import '../sync/network_controller.dart';

class WipeReport {
  final List<String> steps;
  final List<String> failures;
  const WipeReport(this.steps, this.failures);
  bool get complete => failures.isEmpty;
}

/// Emergency zeroization (PS-021), triggered from Settings after explicit confirmation.
///
/// Order: stop radios -> drop in-memory sessions and pairing codes -> delete clinical events,
/// outbox and peer registry (+ VACUUM) -> optionally the personal vault and its key ->
/// optionally destroy this device's identity key (a new identity is created on next start).
class EmergencyWipeService {
  Future<WipeReport> execute({bool includeVault = false, bool rotateIdentity = true}) async {
    final steps = <String>[];
    final failures = <String>[];
    Future<void> step(String name, Future<void> Function() f) async {
      try {
        await f();
        steps.add(name);
      } catch (e) {
        failures.add('$name: ${e.runtimeType}');
      }
    }

    await step('Stopped networking', () => NetworkController().stop());
    await step('Dropped sessions', () async => LanSyncService().dropAllSessions());
    await step('Deleted clinical records and peers', () => DatabaseHelper().emergencyWipe(includeVault: includeVault));
    if (includeVault) {
      await step('Deleted personal vault and key', () => PersonalVaultStore().resetVault());
    }
    if (rotateIdentity) {
      await step('Destroyed device identity', () => NodeIdentity().destroy());
      await step('Created new device identity', () => NodeIdentity().init());
    }
    return WipeReport(steps, failures);
  }
}
