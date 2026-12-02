# Functional Test Results

## Environment and limits

| Item | Value |
|---|---|
| Host | Windows 11 Home 10.0.26300 |
| Flutter / Dart | 3.44.6 stable / 3.12.2 (CI pins Flutter 3.24.0) |
| Android devices attached | **None** (`adb devices` empty) |
| APK build | **FAILED** with installed toolchain (PS-013); see `evidence/logs/flutter_build_apk_debug.log` |

Because no device was available and the APK could not be built, **no on-device UI test was executed**. Every "screen" item below is therefore **BLOCKED** at the UI level. Where the underlying logic could be exercised on the host (probes), the logic result is given separately. Nothing is marked PASS without evidence.

## Feature matrix

| Feature | Implemented | Tested | Result | Evidence |
|---|---|---|---|---|
| App launch / home screen | Yes | No (device) | BLOCKED | PS-013 build failure |
| Patient creation | Yes | Logic | FAIL (tag collision) | P09, PS-008 |
| Patient editing | No | — | NOT IMPLEMENTED | feature-inventory |
| Patient delete | No | — | NOT IMPLEMENTED | — |
| Patient identification tag | Yes | Logic | FAIL | P09 |
| Identicons | No | — | NOT IMPLEMENTED | — |
| START triage engine | Yes | Unit | PASS (engine only) | `flutter_test.log` triage_engine_test |
| START triage form | Yes | Logic | FAIL | P04, P05, PS-005 |
| Re-triage | Yes | Logic | FAIL | P01, P02 |
| JumpSTART | No (Android) | — | NOT IMPLEMENTED | PS-029 |
| Vital signs entry | No | — | NOT IMPLEMENTED | PS-017 |
| Vital signs history | No | — | NOT IMPLEMENTED | PS-017 |
| Clinical observations | Yes | Logic | FAIL | P03, PS-009 |
| AI speech-to-triage | Simulated | Logic | FAIL | P11, PS-003 |
| Audio transcription | Simulated | Logic | FAIL | P11 |
| Transcript editing | Yes | No (device) | BLOCKED | — |
| Medication administration | Yes | Code | FAIL (allergy check unreachable) | PS-017, PS-028 |
| Photo / wound capture | Simulated | Logic | FAIL | P06, PS-016 |
| Patient search | No | — | NOT IMPLEMENTED | PS-022 |
| Search heatmap | Simulated | Code | FAIL | PS-022 |
| Location tracking | Partial | Code | FAIL | PS-023 |
| Emergency alerts / SOS | No | — | NOT IMPLEMENTED | — |
| Incident (operation) management | Partial | Code | FAIL (single hard-coded op) | inventory |
| Settings & permissions | No | — | NOT IMPLEMENTED | PS-014 |
| Role switching / RBAC | Partial | Logic | FAIL | P07, P08, PS-011 |
| Duty modes | Partial | Code | FAIL (DORMANT) | PS-026 |
| Divergence resolution dialog | Yes | No (device) | BLOCKED (logic FAIL, see PS-004) | — |
| Delta updates | Simulated | Code | FAIL | PS-037 |
| Personal profile | No UI | — | NOT IMPLEMENTED (UI) | PS-020 |
| Personal medical vault (crypto layer) | Yes | Unit | PASS (library only) | `flutter_test.log` persistence_test |
| Data persistence (SQLite) | Yes | Unit | PASS (host, sqflite_ffi) | persistence_test |
| Emergency zeroization | Not connected | — | NOT IMPLEMENTED (UI) | PS-021 |
| Bluetooth | Partial | Logic | FAIL | bluetooth-test-results.md |
| Device pairing | Yes | Logic + e2e | FAIL | pairing-and-identity-results.md |
| Offline storage | Yes | Unit | PASS (host) / BLOCKED (device) | offline-test-results.md |
| CRDT sync | Partial | Logic + e2e | FAIL | crdt-sync-results.md |

## Per-screen checklist (requested items)

### Home screen
| Check | Result | Note |
|---|---|---|
| Opens | BLOCKED | No build/device |
| NEW CASUALTY creates record | BLOCKED (UI) | Logic writes one `PATIENT_CREATED` event; no duplicate check needed since UUIDs |
| SYNC PEERS dialog | BLOCKED (UI) | PIN shown blank after 60 s (P15) |
| Role / mode menus | BLOCKED (UI) | Code issues PS-026, PS-034 |
| Pull-to-refresh | BLOCKED | — |
| List rendering | BLOCKED (UI); FAIL (logic) | Crashes on malformed peer timestamp (P18, PS-019) |
| Back navigation | BLOCKED | Standard `Navigator.push` / `then(_refreshState)` |
| Validation / error messages | BLOCKED | Sync dialog has host/PIN empty checks |

### Casualty dossier
| Check | Result | Note |
|---|---|---|
| Opens for existing patient | BLOCKED | — |
| Observation form validation | BLOCKED (UI) | Empty text is silently ignored (no message) |
| Triage form | FAIL (logic) | PS-005 |
| Meds form | BLOCKED (UI) | Empty drug silently ignored; no dosage validation |
| Photo form | FAIL (logic) | PS-010, PS-016 |
| Layout at phone width | NOT TESTED | Suspected overflow (PS-039) |
| Data after restart | PASS (host DB) | Events durable; projection defects apply |

## Automated suites run

| Suite | Command | Result | Log |
|---|---|---|---|
| Flutter unit/widget | `flutter test` | **53/53 pass** | `evidence/logs/flutter_test.log` |
| Dart analyzer | `flutter analyze` | **FAIL: 1 error**, 18 deprecation infos | `evidence/logs/flutter_analyze.log` |
| Flutter integration | `flutter test integration_test/` | **Not run: no `integration_test/` directory exists** | `evidence/logs/flutter_integration_test.log` |
| Debug APK build | `flutter build apk --debug` | **FAIL** (AGP 8.5 < 8.6) | `evidence/logs/flutter_build_apk_debug.log` |
| Node all | `npm test` (Node 26.13) | **104/104 pass** | `evidence/logs/npm_test.log` |
| Protocol | `npm run test:protocol` | **8/8 pass** | `evidence/logs/npm_test_protocol.log` |
| Electron | `npm run test:electron` | **33/33 pass** | `evidence/logs/npm_test_electron.log` |
| Backend mesh endpoints (not in npm scripts) | `node --experimental-strip-types --test …mesh_sync_endpoints.test.ts` | **7/7 pass** | `evidence/logs/mesh_sync_endpoints.log` |
| Same Node suites on Node 20 / 23.0 | — | Fail to start (env) | `evidence/logs/env_failures/` |
| QA probes | `flutter test ../../qa-report/probes/…` | 16 + 2 probes, all confirm bugs | `audit_probes.log`, `sync_exfil_probes.log` |

**Why the green suites miss these bugs.** The existing Flutter tests call `setNodeId(...)` and `setPairingPin(...)` with long TTLs, use distinct peer IDs, construct events by hand with the correct payload keys, and never import the UI or theme. So they exercise a configuration the shipped app never runs in.
