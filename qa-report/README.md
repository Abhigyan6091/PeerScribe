> **v1.2.0 follow-up (2026-11-28):** the fixes for this audit are on branch `fix/v1.2.0-stabilization`.
> See [fixed-bugs.md](fixed-bugs.md), [remaining-bugs.md](remaining-bugs.md),
> [regression-results.md](regression-results.md), [security-verification.md](security-verification.md),
> [android-build-results.md](android-build-results.md), [two-device-sync-results.md](two-device-sync-results.md),
> [bluetooth-field-test.md](bluetooth-field-test.md) and [feature-verification.md](feature-verification.md).
> Everything below is the original v1.1.3 audit, unchanged.

# PeerScribe QA Audit — v1.1.3 (commit `f20575b`), 2026-11-27

## Verdict

**PeerScribe is not fit for real disaster-response use in its current form.**

- **Local record-keeping** (SQLite, append-only events, outbox) works at the unit level.
- **The clinical layer** gives wrong triage in common cases.
- **Several headline features are simulated**: speech-to-triage, the camera, the search heatmap and delta updates.
- **"BLE mesh" is discovery only**, and that discovery leaks the pairing PIN.
- **Any nearby device can pull the clinical outbox without user action.**
- **Two Android phones cannot sync with each other**, because every install has the same identity.

## Scope and limits (read first)

- **No Android device was attached** (`adb devices` empty), and **the APK does not build** with the installed Flutter 3.44.6 (PS-013; CI pins 3.24.0). Every on-device, Bluetooth-on-air, permission, performance and battery test is therefore **BLOCKED**. No screenshots or recordings exist, and none were fabricated.
- To compensate, **18 probe tests** (`qa-report/probes/`) run the real app logic on the host. Two of them run end-to-end against the repo's own Node LAN peer process. Each probe asserts the buggy behaviour, so its passing run is the evidence.
- No application source was modified. The only additions are `qa-report/` and the Flutter `build/` output from the failed APK attempt.

## Feature matrix

| Feature | Implemented | Tested | Result | Evidence |
|---|---|---|---|---|
| Patient creation | Yes | Logic | FAIL (tag collision) | [PS-008](bug-report.md#high), P09 |
| Patient edit / delete | No | — | NOT IMPLEMENTED | [inventory](feature-inventory.md) |
| START triage (engine) | Yes | Unit | PASS | `flutter_test.log` |
| START triage (form, as shipped) | Yes | Logic | FAIL | [PS-005](bug-report.md#ps-005--start-triage-form-gives-the-wrong-category-for-key-presentations) |
| Re-triage / triage history | Yes | Logic | FAIL | PS-004, PS-007 |
| JumpSTART | No (Android) | — | NOT IMPLEMENTED | PS-029 |
| Vital signs entry / history | No | — | NOT IMPLEMENTED | PS-017 |
| Clinical observations | Yes | Logic | FAIL | PS-009, P03 |
| AI speech-to-triage / transcription | Simulated | Logic | FAIL | PS-003, P11 |
| Transcript editing | Yes | — | BLOCKED | no device |
| Medication + allergy check | Partial | Code | FAIL | PS-017, PS-028 |
| Photo capture | Simulated | Logic | FAIL | PS-016, PS-010 |
| Patient search | No | — | NOT IMPLEMENTED | PS-022 |
| Location tracking | Partial | Code | FAIL | PS-023 |
| Emergency alerts | No | — | NOT IMPLEMENTED | — |
| Settings & permissions | No | — | NOT IMPLEMENTED | PS-014 |
| Personal profile / vault UI | No | — | NOT IMPLEMENTED | PS-020 |
| Vault crypto (library) | Yes | Unit | PASS | `flutter_test.log` |
| Offline storage | Yes | Unit (host) | PASS (host) / BLOCKED (device) | [offline](offline-test-results.md) |
| Bluetooth (discovery) | Partial | Logic | FAIL | [bluetooth](bluetooth-test-results.md), P12–P13 |
| Bluetooth (data sync) | No | — | NOT IMPLEMENTED | PS-015 |
| Device pairing | Yes | Logic + e2e | FAIL | [pairing](pairing-and-identity-results.md), P15 |
| Remove paired device | No | — | NOT IMPLEMENTED | PS-025 |
| LAN sync phone↔desktop | Yes | Existing e2e | PASS (host, test config) | `cross_platform_lan_sync_test.dart` |
| LAN sync phone↔phone | Yes | e2e | FAIL | PS-006, P17 |
| CRDT / conflict handling | Partial | Logic | FAIL | [crdt](crdt-sync-results.md) |
| Security of sync | Partial | e2e | FAIL | [security](security-audit.md), P16 |
| Emergency zeroization | Not connected | — | NOT IMPLEMENTED (UI) | PS-021 |
| Performance | — | — | NOT TESTED | [performance](performance-results.md) |

## Automated suites

| Suite | Result |
|---|---|
| `flutter test` | 53/53 pass |
| `flutter analyze` | **1 error** (theme.dart:33) |
| `flutter test integration_test/` | no such directory |
| `flutter build apk --debug` | **fails** |
| `npm test` | 104/104 pass (Node 26; fails to start on Node 20 / 23.0) |
| `npm run test:protocol` | 8/8 pass |
| `npm run test:electron` | 33/33 pass |
| `mesh_sync_endpoints.test.ts` (not in any npm script) | 7/7 pass |

The green suites miss these bugs because they configure the services differently from the shipped app (custom node IDs, long PIN TTLs, hand-built events) and never exercise the UI.

## Bugs found

40 bugs: **7 Critical, 10 High, 16 Medium, 7 Low**. Details are in [bug-report.md](bug-report.md).

## Prioritized fix list

1. **Stop the data leak (PS-001, PS-002).** Remove the PIN from the BLE beacon, disable auto-sync to unpaired peers, and show the SAS for confirmation.
2. **Give each install a real identity (PS-006, PS-008).** Use a persistent keypair, derive the node ID from it, and use it as `actorId`. Make tags collision-free.
3. **Fix the triage projection (PS-004, PS-007, PS-027).** Latest-causal-wins, divergence only for concurrent events (use the vector clocks), and always resolvable.
4. **Complete the START form (PS-005).** Add RR, airway reposition and CRT inputs. Add JumpSTART (PS-029).
5. **Remove or clearly label simulated features (PS-003, PS-016, PS-022, PS-023, PS-037)** so fabricated text, images or locations never enter a patient record.
6. **Fix the data-loss and visibility bugs (PS-009, PS-010, PS-019)**, which are small, contained changes.
7. **Make pairing usable (PS-012, PS-025).** Add a "Generate code" button, persist pairings, and add unpair/revoke.
8. **Sign events and enforce roles on ingest (PS-011).**
9. **Implement vitals, injury and allergy entry (PS-017)** so the allergy safety check can actually fire.
10. **Make offline sync robust:** request runtime permissions (PS-014), chunk bundles (PS-018), retry automatically (PS-024), add a foreground service, and silence radios in DORMANT (PS-026).
11. **Fix the toolchain:** AGP ≥ 8.6 and `CardThemeData` (PS-013), a release signing config (PS-031), Node `engines` (PS-038).
12. **Run the two-phone field drill on real hardware**, then re-run this audit's BLOCKED rows.

## Files

[feature-inventory](feature-inventory.md) · [functional](functional-test-results.md) · [bluetooth](bluetooth-test-results.md) · [pairing & identity](pairing-and-identity-results.md) · [offline](offline-test-results.md) · [database](database-integrity-results.md) · [CRDT/sync](crdt-sync-results.md) · [security](security-audit.md) · [performance](performance-results.md) · [bugs](bug-report.md) · [regression plan](regression-test-plan.md) · [evidence](evidence/README.md) · [probes](probes/)
