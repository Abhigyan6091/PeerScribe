# Bug Report — PeerScribe v1.1.3 (commit `f20575b`)

Audit date: 2026-11-27. No application source was modified.

**How to read the "Device" field.** No Android phone was attached to the audit machine, and the APK does not build with the installed toolchain (PS-013). Every bug below was confirmed in one of three ways:
- **Probe**: a test in `qa-report/probes/` that runs the real app code on the host (Windows 11, Flutter 3.44.6 / Dart 3.12.2). Output is in `evidence/logs/audit_probes.log` and `evidence/logs/sync_exfil_probes.log`.
- **Code**: read directly from the source, with no runtime confirmation.
- **Build**: toolchain output.

Each probe asserts the buggy behaviour. It passes while the bug exists and fails once the bug is fixed.

| ID | Severity | Title | Confirmed by |
|---|---|---|---|
| PS-001 | Critical | BLE beacon broadcasts the pairing PIN to anyone nearby | Probe P12 |
| PS-002 | Critical | Any BLE beacon triggers automatic pairing and upload of all clinical data | Probe P13, P16 |
| PS-003 | Critical | "On-device Whisper" returns a hard-coded clinical transcript for any audio | Probe P11 + Code |
| PS-004 | Critical | Re-triaging a patient turns them UNASSESSED, with no way to resolve it | Probe P01 |
| PS-005 | Critical | START triage form hard-codes RR=24 and skips the airway-repositioning step | Probe P04, P05 + Code |
| PS-006 | Critical | Every install has the same node identity, so phone-to-phone sync cannot work | Probe P10, P14, P17 |
| PS-007 | Critical | After one divergence resolution, later triage changes are silently ignored | Probe P02 |
| PS-008 | High | Casualty tags collide across devices (TAG-1000 on every phone) | Probe P09 |
| PS-009 | High | Clinical observation text is dropped from the patient view | Probe P03 + Code |
| PS-010 | High | Photo events from the default medic role are rejected by every peer | Probe P06 |
| PS-011 | High | RBAC can be bypassed: role-less, unsigned events are accepted | Probe P07, P08 |
| PS-012 | High | Pairing is only possible in the first 60 s after launch, and only once | Probe P15 |
| PS-013 | Medium | APK does not build on current Flutter stable (AGP 8.5, `CardTheme`) | Build |
| PS-014 | High | No runtime permission requests, so BLE, GPS and mic fail silently on Android 12+ | Code |
| PS-015 | High | "BLE mesh" carries no clinical data and needs a shared IP network | Code |
| PS-016 | High | Camera never used: "forensic photos" are synthetic coloured circles | Code |
| PS-017 | High | Vitals, injury and allergy entry are not implemented, so the allergy check never fires | Code |
| PS-018 | High | Whole outbox sent in one bundle: >500 events or >2 MB makes sync fail permanently | Code |
| PS-019 | Medium | One malformed peer timestamp crashes the casualty list (RangeError) | Probe P18 + Code |
| PS-020 | Medium | Personal profile / vault / registration have no UI | Code |
| PS-021 | Medium | Emergency zeroization is not reachable from the UI | Code |
| PS-022 | Medium | No patient search; "Search Heatmap" shows a hard-coded Kathmandu location | Code |
| PS-023 | Medium | Location is never attached to patients (geohash hard-coded `u15ek200`); GPS silently falls back to simulated data | Code |
| PS-024 | Medium | No automatic outbox retry; pending events only move on a manual SYNC | Code |
| PS-025 | Medium | Pairings are in-memory only; there is no "remove device" | Code |
| PS-026 | Medium | DORMANT ("radio silence") leaves the HTTP server, mDNS and BLE running | Code |
| PS-027 | Medium | Divergence detection ignores causality (vector clocks unused) | Code |
| PS-028 | Medium | Allergy check is substring-only; drug-class allergies are missed | Code |
| PS-029 | Medium | JumpSTART (paediatric) not available on Android | Code |
| PS-030 | Medium | Discovery is unreliable: no Wi-Fi MulticastLock; JSON on port 5353 is not mDNS | Code |
| PS-031 | Medium | Release APK signed with the debug key | Code |
| PS-032 | Medium | Typed observations are labelled `VOICE_DICTATION_ASR` with 0.98 confidence | Code |
| PS-033 | Medium | Nostr gateway (TS): non-constant-time secp256k1; geohash in plaintext tags | Code |
| PS-034 | Low | Role picker is unauthenticated; NEW CASUALTY ignores the selected role | Code |
| PS-035 | Low | Unauthenticated `/sync/info` leaks node and outbox metadata; 500s echo exceptions | Code |
| PS-036 | Low | SQLite foreign keys never enabled | Code |
| PS-037 | Low | Version strings inconsistent (v1.0 / 1.0.0 / 1.1.3); "Delta update" is a static dialog | Code |
| PS-038 | Low | Node tests need Node ≥ 22.6 with `node:sqlite`; no `engines` field; one suite never run | Run |
| PS-039 | Low | Dossier action row (4 buttons) likely overflows on phone widths | Code (suspected, NOT TESTED) |
| PS-040 | Low | Wi-Fi Direct channel has no native implementation | Code |

---

## Critical

### PS-001 — BLE beacon broadcasts the pairing PIN
- **Feature:** Device pairing / BLE discovery  **Screen:** none (background service)
- **Severity:** Critical  **Priority:** P0
- **Device / Android:** not run on a device; host probe (Flutter 3.44.6)
- **Preconditions:** App launched. `LanSyncService._initDiscoveryServices` starts BLE advertising automatically.
- **Steps:** Start `BleMeshService.startAdvertising` with the service's PIN, then capture the payload sent to the native channel.
- **Expected:** The PIN is an out-of-band secret. It is never transmitted.
- **Actual:** The beacon JSON is `{id, r, g, p, ip, pin: "TACTICAL-123456"}`. The native side serves it from an unauthenticated, readable GATT characteristic (`PROPERTY_READ`, `PERMISSION_READ`), so any BLE scanner in range can read the PIN.
- **Evidence:** `evidence/logs/audit_probes.log` → `P12 advertised payload=…pin: TACTICAL-123456`
- **Root cause:** The PIN is included in the advertised beacon.
- **File:** [ble_mesh_service.dart:85](../apps/android-flutter/lib/core/sync/ble_mesh_service.dart#L85), [lan_sync_service.dart:331-338](../apps/android-flutter/lib/core/sync/lan_sync_service.dart#L331), MainActivity.kt `setupGattServer`
- **Suggested fix:** Remove `pin` from the beacon. Show the PIN or a QR code only on screen, and require the user to enter or scan it on the other device. Confirm the SAS code that is already computed.
- **Regression test:** Assert that the advertised payload has no `pin` key and that no field equals `pairingPin`.

### PS-002 — Any BLE beacon triggers automatic pairing and upload of the full clinical outbox
- **Feature:** BLE auto-sync / data confidentiality  **Severity:** Critical  **Priority:** P0
- **Preconditions:** The app is scanning (it starts automatically). The phone has patient events in its outbox.
- **Steps:** Inject one `onDeviceDiscovered` beacon whose `ip`/`p` point to an attacker-controlled peer and whose `pin` is the attacker's own PIN.
- **Expected:** Nothing is sent without explicit user consent and a verified peer identity.
- **Actual:** `syncWithPeer` runs immediately. It pairs with the attacker (who knows its own PIN), encrypts the phone's outbox *to the attacker*, and uploads it. The attacker acknowledges the events, so they leave the phone's outbox and will **not** be relayed to legitimate peers.
- **Evidence:** `evidence/logs/sync_exfil_probes.log` →
  `P16 attacker now holds: [PATIENT_CREATED {ephemeral_id: TAG-1000}, ALLERGY_RECORDED {allergy: Penicillin}]`
  `P16 phone outbox after = 0`
  `P13 rogue server received: [POST /api/v1/sync/pair-init] (no user action taken)`
- **Root cause:** `if (isNewPeer && autoSync && pin.isNotEmpty) LanSyncService().syncWithPeer(...)`. The beacon's IP, port and PIN are all trusted.
- **File:** [ble_mesh_service.dart:178](../apps/android-flutter/lib/core/sync/ble_mesh_service.dart#L178), [lan_sync_service.dart:339](../apps/android-flutter/lib/core/sync/lan_sync_service.dart#L339)
- **Suggested fix:** Disable auto-sync to unpaired peers. Only allow sync with peers the user has paired and whose long-term public key is pinned. Never take a PIN from the radio.
- **Regression test:** Start a rogue peer, inject a beacon, and assert that the rogue peer receives zero requests and the outbox count is unchanged.

### PS-003 — "On-device Whisper" returns fabricated clinical transcripts
- **Feature:** AI speech-to-triage / audio transcription  **Screen:** Casualty dossier → VOICE/INTAKE
- **Severity:** Critical (fabricated clinical data)  **Priority:** P0
- **Steps:** (a) Feed two different non-silent audio buffers to `OfflineWhisperService.transcribeAudioSamples`. (b) Inspect the native `transcribeAcousticPcm` handler. (c) In the UI, tap a 🎙️ chip.
- **Expected:** Real speech recognition of microphone audio, or a clear "not available".
- **Actual:** Both buffers return the same sentence: *"respiratory rate 28 … open compound fracture left femur"*, at a fabricated confidence of 0.975. The "model weights" are `Random(1337)`. Kotlin returns the same kind of hard-coded sentence with `confidence 0.96`. No code records from the microphone (no audio plugin, no `AudioRecord`). The UI chips insert preset text.
- **Evidence:** `audit_probes.log` P11. Code: [offline_whisper_service.dart:232](../apps/android-flutter/lib/core/ai/offline_whisper_service.dart#L232), MainActivity.kt `decodeQuantizedAcousticPcm` (line 597)
- **Suggested fix:** Remove the feature or label it "DEMO — not patient data" until a real ASR model and mic capture exist. Never pre-fill clinical text from presets without the clinician confirming it.
- **Regression test:** Distinct audio inputs must give distinct transcripts, or the feature reports "unavailable".

### PS-004 — Re-triaging a patient sets them to UNASSESSED with no way to resolve
- **Feature:** Patient triage  **Screen:** Home list, Casualty dossier
- **Severity:** Critical  **Priority:** P0
- **Steps:** Create a casualty → TRIAGE → GREEN. The patient deteriorates → TRIAGE → RED (same device, same medic).
- **Expected:** Active triage = RED (a sequential update, not a conflict).
- **Actual:** `activeTriage = UNASSESSED` and the label reads "UNRESOLVED DIVERGENCE (GREEN vs RED)". `divergenceFlags` is empty, so the dossier shows **no RESOLVE button**. A RED patient is displayed grey/unassessed permanently.
- **Evidence:** `audit_probes.log` P01
- **Root cause:** The projection treats *any* two distinct categories in the history as a divergence, regardless of author or order.
- **File:** [patient_projection.dart:201](../apps/android-flutter/lib/core/clinical/patient_projection.dart#L201)
- **Suggested fix:** Use the latest causally ordered triage. Flag divergence only for *concurrent* assessments (vector clocks), and always create a resolvable flag.
- **Regression test:** GREEN→RED by one actor must project RED. Concurrent GREEN/RED must project a divergence with a resolvable flag.

### PS-005 — START triage form gives the wrong category for key presentations
- **Feature:** START triage  **Screen:** Dossier → TRIAGE
- **Severity:** Critical  **Priority:** P0
- **Actual (code):** `int respRate = 24;` has no input control, so RR > 30 or < 10 can never produce RED. The form has no "breathes after airway repositioning" question, so every non-breathing patient is tagged **BLACK** immediately. There is no capillary-refill input.
- **Evidence:** `audit_probes.log` P04 (apnoeic → BLACK), P05 (UI path → YELLOW where RR 36 should be RED). [casualty_dossier.dart:780](../apps/android-flutter/lib/ui/casualty_dossier.dart#L780)
- **Expected:** The full START algorithm: walk → breathing → reposition airway → RR thresholds → perfusion (radial pulse / CRT) → mental status.
- **Suggested fix:** Add an RR numeric input (or >30 / <10 toggles), an airway-reposition step, and a CRT option. Pass all of them to `evaluateStart`.
- **Regression test:** A widget test drives the form for each START branch and asserts the stored `triage_category`.

### PS-006 — Every install shares the identity `node_mobile_flutter`
- **Feature:** Device identity / sync / discovery  **Severity:** Critical  **Priority:** P0
- **Actual:** `setNodeId` is never called outside tests, and every event's `actorId` is the literal `'node_mobile_flutter'`. As a result:
  1. mDNS/UDP discovery drops other phones as "self" (P14 discovered `[rogue…, node_laptop_x]`, and the second phone is missing).
  2. The sync server returns `outbox.where(actorId != claimedPeerId)`, which is empty between two phones. In P17, phone A sent 1 event and **received 0**, while phone B held `evt_phoneB_1`.
  3. Vector clocks and actor sequences from different phones merge into one key, so concurrency cannot be detected.
- **Evidence:** `audit_probes.log` P10, P14; `sync_exfil_probes.log` P17
- **File:** [lan_sync_service.dart:162](../apps/android-flutter/lib/core/sync/lan_sync_service.dart#L162), [mdns_discovery_service.dart:189](../apps/android-flutter/lib/core/sync/mdns_discovery_service.dart#L189), [lan_sync_service.dart:741](../apps/android-flutter/lib/core/sync/lan_sync_service.dart#L741), all `actorId: 'node_mobile_flutter'` literals in `ui/`
- **Suggested fix:** On first run, generate a persistent keypair and derive the node ID from the public key. Use it everywhere for `actorId`.
- **Regression test:** Two fresh installs must have different node IDs. Two-instance sync must exchange both outboxes.

### PS-007 — After one resolution, later triage is ignored forever
- **Severity:** Critical  **Priority:** P0
- **Steps:** GREEN → (divergence) → RESOLVED as YELLOW → later re-triage BLACK.
- **Actual:** Stays YELLOW. The newer clinical update silently disappears from the projection.
- **Evidence:** `audit_probes.log` P02. [patient_projection.dart:197](../apps/android-flutter/lib/core/clinical/patient_projection.dart#L197)
- **Suggested fix:** A resolution applies only to the flags it names, and only to events causally before it. Later triage events win.
- **Regression test:** resolve → re-triage must project the new category.

## High

### PS-008 — Casualty tags collide across devices
- `ephemeralTag = 'TAG-${1000 + (allEvents.length * 37) % 9000}'` depends only on the local event count. Every phone's first casualty is **TAG-1000**, and once synced two different patients share a tag. Tags also repeat on the same device every 9000 events. **Evidence:** P09; [home_screen.dart:99](../apps/android-flutter/lib/ui/home_screen.dart#L99). **Fix:** derive the tag from the node ID plus a per-node counter, or from a random base32 code with a check digit. Show the node prefix. **Regression:** two stores with N events produce different tags.

### PS-009 — Observation text is dropped
- The dossier writes `payload.observation`, but the projection reads `payload.text`, so notes project to `''`. The dossier also has no notes/observations section, so a committed observation only appears as an `OBSERVATION_RECORDED` row in the audit trail. The raw payload stays in SQLite. **Evidence:** P03; [casualty_dossier.dart:65](../apps/android-flutter/lib/ui/casualty_dossier.dart#L65) vs [patient_projection.dart:115](../apps/android-flutter/lib/core/clinical/patient_projection.dart#L115). **Fix:** use one shared key and render a notes card. **Regression:** commit an observation, then find its text on the dossier.

### PS-010 — Photos from the default medic role never sync
- `actorRole: widget.currentRole.name.toUpperCase()` produces `MEDICALRESPONDER`. The peer's `validate()` rejects it (`Invalid actor_role: MEDICALRESPONDER`). The event is never acknowledged, so it stays in the outbox and is re-sent forever, while the UI reports sync success. **Evidence:** P06; [casualty_dossier.dart:459](../apps/android-flutter/lib/ui/casualty_dossier.dart#L459). **Fix:** use one enum→wire-role mapper (as `_recordMedication` already does). **Regression:** every `ResponderRole` maps to a role that `validate()` accepts.

### PS-011 — RBAC can be bypassed
- `validate()` checks capabilities only `if (actorRole != null)`. Triage, observation and resolution events from the Flutter UI carry no role, and events are unsigned (the Flutter code has no Ed25519 at all). Any paired peer, including the attacker in PS-002, can inject `TRIAGE_STATUS_CHANGED` or `DIVERGENCE_RESOLVED`. The role picker on the home screen is also unauthenticated. **Evidence:** P07, P08; [event_model.dart:159](../apps/android-flutter/lib/core/protocol/event_model.dart#L159). **Fix:** make the role mandatory, sign events with the device key, verify the signature and the role binding on ingest. **Regression:** a role-less or unsigned event is rejected.

### PS-012 — Pairing only works in the first 60 s after launch, and only once
- The PIN is created when the singleton is first used, with a 60 s TTL and single use. `setPairingPin` has no UI. After 60 s the dialog's "This Device PIN" is blank and pair-init returns **401**, and after one successful pairing no further device can pair until the app restarts. **Evidence:** P15 (`PIN after 62 s=""`, `HTTP 401 … window is closed`). **Fix:** add a "Generate pairing code" button with a visible countdown. **Regression:** generating a new PIN after expiry allows pairing.

### PS-014 — No runtime permission requests
- The manifest declares BLUETOOTH_SCAN/ADVERTISE/CONNECT, FINE_LOCATION, RECORD_AUDIO and CAMERA, but there is no `requestPermissions` call and no permission plugin. On Android 12+ the native code catches `SecurityException` and returns `false`, and Dart ignores the result (`catch (_) {}`). The sync dialog shows "Listening for … BLE responders…" indefinitely. `BLUETOOTH`/`BLUETOOTH_ADMIN` lack `maxSdkVersion="30"`. *Not verified on a device.* **Fix:** request permissions in context, surface denial states, and handle a disabled adapter.

### PS-015 — "BLE mesh" carries no clinical data
- BLE only advertises a beacon and lets peers read it over GATT (no write characteristic and no data exchange). All clinical data goes over HTTP to the IP in the beacon, so both phones need the same Wi-Fi or hotspot. With no network the beacon IP is `127.0.0.1`. There is no relay or multi-hop over BLE. The README's "BLE mesh" claim is not met.

### PS-016 — Camera is never used
- Native `capturePhoto` draws coloured circles on a 640×480 bitmap (`generateTacticalPhoto`, MainActivity.kt:615), and the Dart fallback synthesizes images too. These are stored as "FORENSIC PHOTO EVIDENCE" with a SHA-256 checksum, against a real patient. **Fix:** use the real camera (CameraX / `image_picker`), or block the feature.

### PS-017 — Vitals, injuries and allergies cannot be entered
- No Flutter code creates `VITALS_RECORDED`, `INJURY_RECORDED` or `ALLERGY_RECORDED`. There is no vitals form, history or trend. Allergies only arrive via a vault snapshot, and the vault has no UI (PS-020), so the medication allergy-conflict dialog ("Validated against documented patient allergies") can never trigger for patients created on the phone.

### PS-018 — Oversized outbox makes sync fail permanently
- `createOutboxBundle` sends the *entire* outbox. The receiver rejects more than 500 events (400) and more than 2 MB (413), and photos are inline base64. The client marks every event failed and retries the same oversize bundle forever. There is no chunking. [lan_sync_service.dart:721](../apps/android-flutter/lib/core/sync/lan_sync_service.dart#L721). **Fix:** page the outbox and move photos to a separate chunked transfer.

## Medium

- **PS-013 — Does not build on current Flutter stable.** `flutter build apk --debug` (Flutter 3.44.6) fails: *"Android Gradle Plugin version 8.5.0 is lower than Flutter's minimum supported version 8.6.0"* ([settings.gradle.kts:22](../apps/android-flutter/android/settings.gradle.kts#L22)). `flutter analyze` then reports an **error**: `CardTheme` is not assignable to `CardThemeData?` ([theme.dart:33](../apps/android-flutter/lib/ui/theme.dart#L33)). CI pins 3.24.0, so this is latent there. Logs: `flutter_build_apk_debug.log`, `flutter_analyze.log`.
- **PS-019 — One malformed peer timestamp crashes the list.** `validate()` accepts any `DateTime.tryParse`-able value (e.g. `2026-11-27`). The home list then calls `updatedAtUtc.substring(11, 16)` and throws a RangeError, breaking the casualty list for every patient. P18; [home_screen.dart:756](../apps/android-flutter/lib/ui/home_screen.dart#L756).
- **PS-020 — No profile, registration or vault UI.** `PersonalVaultStore` (AES-GCM, key in `flutter_secure_storage`) is never loaded by the UI. `generateEmergencySnapshot` reads `_cachedProfile`, which is never populated, so "ATTACH VAULT SNAPSHOT" always reports "No emergency health profile configured".
- **PS-021 — Emergency zeroization unreachable.** `wipeOperationalData` / `wipeAllOperationalData` exist in `DatabaseHelper` but no UI or gesture calls them. In-memory session keys are not scrubbed. `EmergencyWipeService` exists only in the TS core engine, which Android does not use.
- **PS-022 — No search; fake heatmap.** There is no patient search or filter. The "Search Heatmap" receives `'Kathmandu Sector 4 (u15ek200)'` and `'8 min ago'` as constants ([casualty_dossier.dart:873](../apps/android-flutter/lib/ui/casualty_dossier.dart#L873)) and draws seeded random particles.
- **PS-023 — Location not linked to patients.** Every patient gets `sector_geohash: 'u15ek200'` ([home_screen.dart:112](../apps/android-flutter/lib/ui/home_screen.dart#L112)). `GpsService` starts only when the mode menu changes. On a channel exception it emits **simulated Kathmandu coordinates** with no visible label ([gps_service.dart:114](../apps/android-flutter/lib/core/location/gps_service.dart#L114)).
- **PS-024 — No automatic retry.** `markOutboxAttemptFailed` bumps `retry_count`, but no timer, connectivity listener or WorkManager job retries. BLE auto-sync fires only on a peer's *first* sighting.
- **PS-025 — Pairing not persistent, no unpair.** Sessions live in `_clientSessions` / `_activeSessions` (memory only). The `peers` table and `savePeer` / `deletePeer` are never used. Restarting either device loses the pairing, there is no "remove paired device" action, and there is no way to revoke a peer.
- **PS-026 — DORMANT does not silence radios.** It only blocks the Sync dialog and stops GPS. The HTTP server (0.0.0.0:4322), UDP announcements every 5 s and BLE advertising keep running.
- **PS-027 — Divergence detection ignores causality.** `SemanticSafetyAnalyzer` flags any incoming triage that differs from the current one, even if it is causally later. `VectorClock` is never used in production code, and Lamport values are `allEvents.length + 1` rather than `max(seen) + 1`.
- **PS-028 — Substring-only allergy check.** `drug.contains(allergy) || allergy.contains(drug)`. "Penicillin" vs "Amoxicillin" is not flagged. No drug-class table.
- **PS-029 — JumpSTART missing on Android.** It exists only in `packages/core-engine` (TS). Children are triaged with adult START.
- **PS-030 — Discovery unreliable on Android Wi-Fi.** No `WifiManager.MulticastLock` is acquired (needed to receive multicast on most devices). Packets on 5353 are custom JSON, not DNS-SD, so they won't interoperate with real mDNS tools.
- **PS-031 — Release signed with debug key.** `signingConfig = signingConfigs.getByName("debug")` ([build.gradle.kts:32](../apps/android-flutter/android/app/build.gradle.kts#L32)).
- **PS-032 — Wrong provenance on typed notes.** Every observation is stored with `source: VOICE_DICTATION_ASR, transcriptionConfidence: 0.98`, even when typed.
- **PS-033 — Nostr gateway issues (TypeScript only).** Hand-rolled BigInt secp256k1 (`scalarMult`) is not constant-time. Each event carries `['g', geohash]` in plaintext tags to public relays. The Android app has no Nostr code (`web_socket_channel` is declared but unused).

## Low

- **PS-034** The role picker has no authentication. `_createNewPatient` opens the dossier without passing `currentRole`, so it always uses `medicalResponder`.
- **PS-035** `GET /api/v1/sync/info` is unauthenticated and returns node ID, all IPs, operation ID and outbox count. 500 responses echo `e.toString()`. `usesCleartextTraffic="true"` (bundle content is AES-GCM, but metadata and headers are plaintext).
- **PS-036** The `outbox` FK `ON DELETE CASCADE` is never enforced because `PRAGMA foreign_keys=ON` is never set.
- **PS-037** The AppBar says "PEERSCRIBE v1.0", `/sync/info` reports `appVersion 1.0.0`, `DeltaUpdateManager.currentVersion = '1.0.0'`, and pubspec is 1.1.3. "Check Delta Updates" just shows a static dialog.
- **PS-038** `npm test` fails on Node 20 (`bad option: --experimental-strip-types`) and on Node 23.0 (`No such built-in module: node:sqlite`). It passes on Node 26. There is no `engines` field. `packages/backend-service/tests/mesh_sync_endpoints.test.ts` (7 tests) is not in any npm script.
- **PS-039** *Suspected, NOT TESTED:* the dossier header row places 4 `ElevatedButton.icon`s plus the triage label in one non-wrapping `Row`, likely overflowing at 360–411 dp. It could not be widget-tested because `theme.dart` does not compile on this Flutter (PS-013).
- **PS-040** `WifiP2pService` calls `com.peerscribe.mesh/wifip2p`, which has no native handler, so it throws `MissingPluginException`. It is not referenced by the UI.
