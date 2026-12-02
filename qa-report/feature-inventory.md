# Feature Inventory

Built from the source, not the README. Status values:
- **Full**: works end-to-end in the app.
- **Partial**: parts work, parts are missing or wrong.
- **Simulated**: UI exists but the output is fabricated.
- **Not connected**: code exists but nothing in the UI calls it.
- **Not implemented**: no code.

## Android app (`apps/android-flutter`)

The UI has exactly **two screens** plus dialogs: `HomeScreen` and `CasualtyDossierScreen`, with `SearchHeatmapView` and `DivergenceResolutionDialog` opened from the dossier. There is no router, settings screen, onboarding, login or profile screen.

| Feature (from the request list) | Where | Status | Notes |
|---|---|---|---|
| 1 User registration & identity | — | **Not implemented** | No registration. Node ID is a constant `node_mobile_flutter` (PS-006) |
| 2 Personal profile | `personal_vault_store.dart` | **Not connected** | No UI (PS-020) |
| 3 Patient management (list) | `home_screen.dart` | Partial | List only. No delete, archive or filter |
| 4 Patient creation / editing | `home_screen.dart` `_createNewPatient` | Partial | One-tap create. No demographics. No edit (append-only events) |
| 5 Patient identification / identicons | `home_screen.dart:99` | Partial / **defective** | Count-derived `TAG-xxxx` collides (PS-008). No identicons anywhere in the Flutter code |
| 6 Emergency incident management | `operations` table | Partial | One hard-coded operation `OP_MOBILE_TACTICAL_01`. No create/close UI |
| 7 Patient triage | dossier → TRIAGE | Partial / **defective** | PS-004, PS-007 |
| 8 START triage | `start_triage_engine.dart` + dossier form | Partial / **defective** | Engine is fine. Form lacks RR, airway and CRT inputs (PS-005) |
| 9 JumpSTART triage | TS core-engine only | **Not implemented** on Android | PS-029 |
| 10 Vital signs entry | — | **Not implemented** | Projection supports `VITALS_RECORDED` but nothing creates it (PS-017) |
| 11 Vital signs history | — | **Not implemented** | `p.vitals` never rendered |
| 12 Clinical observations | dossier → VOICE/INTAKE | Partial / **defective** | Saved to DB. Text lost in projection and never shown (PS-009) |
| 13 AI speech-to-triage | `offline_whisper_service.dart`, MainActivity | **Simulated** | Hard-coded transcript; no mic (PS-003). No automatic triage from transcript |
| 14 Audio transcription | same | **Simulated** | PS-003 |
| 15 Transcript editing | observation sheet TextField | Full | The pre-filled text can be edited before commit |
| 16 Patient search | — | **Not implemented** | PS-022 |
| 17 Location tracking | `gps_service.dart`, MainActivity location channel | Partial / **Not connected** | Native LocationManager code exists. No permission request. Not attached to patients. Simulated fallback (PS-023) |
| 18 Emergency alerts | — | **Not implemented** | No `SOS_CREATED` producer in Flutter (only a bundle-priority check) |
| 19 Incident synchronization | `lan_sync_service.dart` | Partial | Works phone↔desktop over LAN. Broken phone↔phone (PS-006). Insecure discovery (PS-001/002) |
| 20 Settings & permissions | — | **Not implemented** | No settings screen. No runtime permission requests (PS-014) |
| 21 Data persistence | `database_helper.dart` (sqflite) | Full (unit level) | Survives close/reopen in tests |
| 22 Personal medical vault | `personal_vault_store.dart`, `vault_key_storage.dart` | **Not connected** | AES-256-GCM plus secure-storage key. Unit tested. No UI |
| 23 Security & encryption | LAN: X25519 + HKDF + AES-256-GCM | Partial | Transport crypto is reasonable. PIN leaked over BLE. No event signatures. No Ed25519 in Flutter |

### Features found in code that were not on the list

| Feature | Where | Status |
|---|---|---|
| Medication administration with RBAC check | dossier → MEDS | Partial. Client-side role check only; allergy check unreachable (PS-017, PS-028) |
| Wound / trauma photo attachment | dossier → PHOTO | **Simulated** image (PS-016). Default-role events rejected by peers (PS-010) |
| Clinical divergence detection and resolution dialog | `semantic_safety_analyzer.dart`, `divergence_modal.dart` | Partial. Ignores causality (PS-027); local re-triage never gets a flag (PS-004) |
| Responder role switching | home AppBar | Partial. Unauthenticated (PS-034) |
| Duty modes FIELD / EMERGENCY / DORMANT | home AppBar | Partial. DORMANT does not silence radios (PS-026) |
| Pairing (X25519 handshake + PIN-bound HKDF + HMAC proofs, lockout after 3 failures) | `lan_sync_service.dart` | Partial. 60 s single-use PIN, no regeneration UI (PS-012), PIN broadcast (PS-001) |
| mDNS / UDP-broadcast discovery | `mdns_discovery_service.dart` | Partial. Custom JSON; ignores same-ID peers (PS-006, PS-030) |
| BLE beacon advertise / scan / GATT read | `ble_mesh_service.dart`, MainActivity | Partial. Discovery only, no data (PS-015) |
| Wi-Fi Direct | `wifi_p2p_service.dart` | **Not implemented** natively (PS-040) |
| Particle-filter search area | `particle_filter_service.dart`, `search_heatmap.dart` | **Simulated** inputs (PS-022) |
| Delta OTA updates | `delta_update_manager.dart` | **Simulated** (static dialog, PS-037) |
| Emergency zeroization | `DatabaseHelper.wipe*` | **Not connected** (PS-021) |
| Durable outbox with ack-based removal | `database_helper.dart` | Full (unit level). No retry scheduler (PS-024) |
| DTN store-and-forward | received events are re-enqueued in outbox | Partial (relay happens only on manual sync) |

## Shared packages (Node / TypeScript; **not used by the Android app**)

| Package | Main modules | Used by | Status |
|---|---|---|---|
| `packages/protocol` | JSON schemas, validator, projection | Node packages, Electron | Full (8/8 tests) |
| `packages/core-engine` | CRDT doc, vector clock, Noise_XX session, Ed25519 identity, ephemeral IDs, Bloom filter, DTN outbox, packet framing/chunker, Nostr gateway (BIP-340), personal vault, emergency wipe, particle filter, START/JumpSTART, rule-based clinical extractor, `whisper_asr.ts` | backend-service, tests | Library-level only. Nostr crypto issues (PS-033) |
| `packages/platform-adapters` | `ble_mock.ts`, `gnss_mock.ts` | tests | **Mocks only.** There is no real BLE adapter for Node |
| `packages/backend-service` | `node_daemon.ts`, `server.ts` | `npm start` | Runs as a Node daemon. Android does not talk to it |
| `packages/ui-app` | static HTML/JS | — | Web demo UI (not audited in depth) |
| `apps/desktop-electron` | LAN sync (CJS), persistence, vault crypto | Electron app | 33/33 tests. Is the peer the Android app actually interoperates with |

**Key architectural finding:** Ed25519 signing, Noise XX, CRDT documents, the Nostr bridge and JumpSTART exist only in the TypeScript packages. The Android app re-implements a smaller subset in Dart and has **none** of them. Claims in the README about the Android client using these mechanisms are not supported by the code.
