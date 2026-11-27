# Fixed bugs — v1.2.0 (branch `fix/v1.2.0-stabilization`)

Status values:
- **Fixed**: the root cause was changed and a regression test passes on the host.
- **Fixed (code)**: the code was changed and compiles into the APK, but needs a physical device to verify.
- **Partial**: part of the bug was fixed; see `remaining-bugs.md` for what is left.

Test files are under `apps/android-flutter/test/` unless noted. "Probe Pnn" refers to the v1.1.3 audit probes in `qa-report/probes/`; each one is now inverted into a regression assertion.

| ID | Sev (v1.1.3) | Status | Root cause | Fix | Regression evidence |
|---|---|---|---|---|---|
| PS-001 | Critical | **Fixed** | PIN embedded in BLE beacon JSON (served over readable GATT) | Beacon is `{v,id,p,ip}`. Codes are shown only on screen, and the handshake binds codes and identity keys | `hardware_services_test` "beacon payload carries only…"; legacy PIN stripped on receive |
| PS-002 | Critical | **Fixed** | `BleMeshService` auto-called `syncWithPeer(beacon ip, beacon pin)` | Discovery only updates the address of already-authorized peers. Sync needs an existing pairing or a code typed by the user | `discovery_regression_test` "unknown device causes zero outbound requests"; `two_node_sync_test` "unauthorized devices cannot exchange data" |
| PS-003 | Critical | **Fixed (code)** | Fake ASR returned a constant sentence | Fake removed. `speech_to_text` (platform recognizer) only pre-fills an editable field. Source and confidence recorded; unavailable/denied states shown | Code removed (`offline_whisper_service.dart`, Kotlin whisper channel). Hardware: BLOCKED |
| PS-004 | Critical | **Fixed** | Projection treated any 2 categories in history as divergence | Causal frontier using `causal_context` vector clocks; conflicts always produce a resolvable flag | `clinical_regression_test` "P01 fixed", "concurrent disagreement…", "delivery order"; `event_model_test` |
| PS-005 | Critical | **Fixed** | UI hard-coded RR = 24 and had no airway or CRT inputs | Full START form with validation, plus JumpSTART | `clinical_regression_test` START branches + validation; `widget/screens_test` "RR 36 → RED", "airway → RED" |
| PS-006 | Critical | **Fixed** | Constant `node_mobile_flutter`; `setNodeId` never called | `NodeIdentity`: per-install Ed25519, node ID = hash of the public key, used as actor ID by `EventFactory` | `two_node_sync_test` identity test and phone↔phone sync in both directions |
| PS-007 | Critical | **Fixed** | A resolution pinned the category forever | A resolution is just a causally later assessment; later triage supersedes it, and concurrent triage re-opens the conflict | `clinical_regression_test` "P02 fixed", "concurrent with a resolution re-opens" |
| PS-008 | High | **Fixed** | Tag derived from local event count | `TAG-XXXX-XXXX` from a CSPRNG (~39.6 bits); UUID entity IDs | `clinical_regression_test` "P09 fixed" (20,000 tags); `two_node_sync_test` distinct tags |
| PS-009 | High | **Fixed** | Wrote `observation`, read `text`; no notes UI | Writes `text`, reads text/observation/note; OBSERVATIONS card added | `clinical_regression_test` "P03 fixed" |
| PS-010 | High | **Fixed** | `enum.name.toUpperCase()` gave `MEDICALRESPONDER` | A single `wireRole()` mapper used everywhere | `clinical_regression_test` "P06 fixed" (all roles) |
| PS-011 | High | **Fixed** (Android) | Unsigned events; RBAC skipped when the role was absent | Ed25519 on every Android event. Verifier checks the signature, key↔actor binding, and that gated events carry a role. Unsigned events are accepted only from the direct authenticated author (legacy desktop) | `two_node_sync_test` "forged, tampered and unsigned relayed…" (3/3 rejected, not acked) |
| PS-012 | High | **Fixed** | One 60 s PIN at singleton creation; no regenerate | "Generate pairing code" (120 s, single use, countdown), cancel | `two_node_sync_test` "pairing codes are on-demand…" (expiry, single use, 3rd device) |
| PS-013 | Medium | **Fixed** | AGP 8.5 < Flutter minimum; `CardTheme` type | AGP 8.11.1, Gradle 8.14.3, Kotlin 2.2.20, `CardThemeData`; CI pinned to 3.44.6 | `evidence/logs/v1.2/flutter_build_apk_debug.log` (`√ Built app-debug.apk`); `flutter analyze` 0 issues |
| PS-014 | High | **Fixed (code)** | No runtime permission requests; failures swallowed | `PermissionsService` (SDK-aware). Native returns PERMISSION_DENIED / BLUETOOTH_OFF / UNSUPPORTED, shown in UI. Legacy BT perms limited to maxSdk 30 | `hardware_services_test` "native status codes are surfaced"; APK manifest (`apk_debug_badging.txt`). On-device: BLOCKED |
| PS-016 | High | **Fixed (code)** | Camera never used; synthetic bitmaps | `image_picker` camera capture, 700 KB cap, SHA-256; synthetic generators removed | `hardware_services_test` camera payload. On-device: BLOCKED |
| PS-017 | High | **Fixed** | No vitals, injury or allergy producers | Vitals (validated ranges), allergy, injury and details forms; history cards | `widget/screens_test` dossier renders vitals and allergies; `clinical_regression_test` allergy divergence |
| PS-018 | High | **Fixed** | Whole outbox in one bundle | Paged bundles (200 events / ~1 MB) both directions with `has_more`; exclusion sets | `two_node_sync_test` "large outboxes sync in bounded pages" (650 events) |
| PS-019 | Medium | **Fixed** | Date-only timestamps accepted; `substring(11,16)` | Strict RFC 3339 validation; safe formatters | `clinical_regression_test` "P18 fixed" |
| PS-020 | Medium | **Fixed** | Snapshot read an unpopulated cache; no profile UI | `buildEmergencySnapshot()` loads first; Profile screen; contacts excluded by default | `persistence_test` vault tests; snapshot code path. UI on device: BLOCKED |
| PS-021 | Medium | **Fixed** | Wipe helpers unreachable | Settings → Emergency wipe (type WIPE): stop radios, drop sessions, delete events/outbox/peers (+ optional vault) with VACUUM, rotate identity | `database_regression_test` "emergency wipe" |
| PS-022 | Medium | **Fixed** | No search; hard-coded heatmap location | Local search; search area from the patient's real last fix, accuracy and age; empty state when no fix exists | `clinical_regression_test` search; `hardware_services_test` estimate tests; `widget/screens_test` search |
| PS-023 | Medium | **Fixed (code)** | Hard-coded geohash; simulated GPS fallback | "Record location" (LocationManager fix), `LOCATION_OBSERVED` event; no fallback | `hardware_services_test` "no simulated fallback". On-device: BLOCKED |
| PS-024 | Medium | **Fixed** | No retry scheduler | `NetworkController` tick + backoff with jitter (15 s → 15 min, persisted); authorized peers synced when seen | `discovery_regression_test` "AUTHORIZED peer seen via BLE is synced automatically", backoff test; `two_node_sync_test` interrupted-sync test |
| PS-025 | Medium | **Fixed** | Sessions memory-only; no unpair | Authorized-peer registry (DB v2), signed reauth, revoke/remove enforced on every request | `two_node_sync_test` "after both apps restart…", "revoking or removing…" |
| PS-026 | Medium | **Fixed** | DORMANT only hid the dialog | DORMANT stops HTTP server, UDP, BLE, foreground service, and drops sessions | `discovery_regression_test` "DORMANT stops the sync server…" |
| PS-027 | Medium | **Fixed** | Analyzer ignored causality | Analyzer compares the causal projection before and after the incoming event | `clinical_regression_test` "safety analyzer flags only concurrent disagreement" |
| PS-028 | Medium | **Partial** | Substring-only matching | Same-class membership tables (penicillins, cephalosporins, NSAIDs, opioids…); cross-class deliberately excluded | `clinical_regression_test` allergy group |
| PS-029 | Medium | **Fixed** | JumpSTART absent on Android | `evaluateJumpStart` (Romig / CHEMM) and form toggle | `clinical_regression_test` JumpSTART branches |
| PS-030 | Medium | **Partial** | No MulticastLock; non-standard packets | MulticastLock acquired during discovery; the protocol is documented honestly as JSON over UDP (not DNS-SD) | Code. On-device: BLOCKED |
| PS-031 | Medium | **Fixed** | Release signed with debug key | `key.properties` / CI secrets; otherwise unsigned. Release workflow refuses unsigned | `android/app/build.gradle.kts`; see `android-build-results.md` |
| PS-032 | Medium | **Fixed** | Every note labelled ASR with 0.98 confidence | `source` is MANUAL_ENTRY or SPEECH_RECOGNITION_REVIEWED; confidence only from the recognizer | `clinical_regression_test` "P03 fixed" (source) |
| PS-033 | Medium | **Partial** | Plaintext geohash tag; non-constant-time secp256k1 | Geohash replaced by keyed blind tag `pg` | `npm test` core_engine + benchmark Nostr tests |
| PS-034 | Low | **Partial** | Role unauthenticated; NEW CASUALTY ignored role | Role persisted, enforced before writing, signed into every event; NEW CASUALTY uses it | `database_regression_test` "role restrictions are enforced before anything is written" |
| PS-035 | Low | **Fixed** (cleartext justified) | `/sync/info` leaked metadata; errors echoed | Minimal `/sync/info`; generic 500 body | `lan_sync_info_test` asserts the absence of outboxCount/ipAddresses/operationId |
| PS-036 | Low | **Fixed** | FK pragma never enabled | `PRAGMA foreign_keys=ON` + WAL in `onConfigure` | `database_regression_test` "foreign keys are enforced and WAL…" |
| PS-037 | Low | **Fixed** | Multiple version strings; fake delta update | `appVersion` constant = pubspec (1.2.0); fake dialog removed | `app_info_test` |
| PS-038 | Low | **Fixed** | No `engines`; suite not in `npm test`; fake lint/build scripts | `engines`, `npm test` includes mesh_sync_endpoints (111 tests), honest scripts | `evidence/logs/v1.2/npm_test.log` |
| PS-039 | Low | **Fixed** | 4 buttons in a non-wrapping Row | `Wrap` action bar | `widget/screens_test` dossier at 360 dp (overflow fails the test) |
| PS-040 | Low | **Fixed** | Wi-Fi P2P channel without native side | Dead code removed | Code removed |

**Totals:** 31 Fixed, 4 Fixed (code, hardware verification pending), 4 Partial (PS-028, PS-030, PS-033, PS-034), 1 not fixed (PS-015). That makes 40. Details of everything not fully fixed are in `remaining-bugs.md`.
