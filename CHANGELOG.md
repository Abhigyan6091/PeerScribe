# Changelog

## 1.2.0 — 2026-11-28 (stabilization release, research prototype)

Fixes the 40 findings of the v1.1.3 QA audit (`qa-report/bug-report.md`); per-bug status is in `qa-report/fixed-bugs.md` and `qa-report/remaining-bugs.md`.

### Security
- **Per-install Ed25519 identity**, stored in Android Keystore-backed secure storage. The node ID is derived from the public key, replacing the constant `node_mobile_flutter` that every install shared (PS-006).
- **Signed events.** Every Android event is signed, and on ingest peers verify the signature and that the signing key matches `actor_id`. Unsigned events are accepted only from the authenticated peer that authored them (legacy desktop). Forged, tampered and role-violating events are rejected and never acknowledged (PS-011).
- **Pairing codes** (`XXXX-XXXX`, ~40 bits, 2-minute lifetime, single use) are generated on demand and shown only on the host's screen. They are no longer broadcast over BLE or UDP (PS-001, PS-012).
- **Identity keys bound to the code.** Each side's identity key is bound to the pairing code inside the handshake, and the same verification code (SAS) is shown on both devices.
- **Authorized peers persist across restarts** and reconnect through signed re-authentication. Peers can be revoked or removed; revocation takes effect on live sessions too (PS-025).
- **No sync with unknown devices.** Discovery (BLE/UDP) never triggers sync with an unknown device (PS-002).
- **Minimal `/sync/info`.** It no longer reveals IPs, outbox size or the operation, and error bodies are generic (PS-035).
- **Release signing** comes only from `key.properties` or CI secrets, never the debug key (PS-031).
- **Emergency wipe** in Settings deletes clinical data, peers and sessions and rotates the identity (PS-021).
- **Nostr (TypeScript):** the plaintext geohash tag is replaced by a keyed blind tag (PS-033, partial).

### Clinical correctness
- **Causal triage projection.** Sequential re-triage updates the category, and only genuinely concurrent disagreement becomes `CONFLICT`, which always has a resolvable flag. Triage recorded after a resolution is honoured (PS-004, PS-007, PS-027).
- **Complete START form:** respiratory-rate input, airway-repositioning step, capillary refill and validation. JumpSTART for children (PS-005, PS-029).
- **New entry forms** for vitals, allergies, injuries and casualty details, with vitals history (PS-017).
- **Allergy check** now matches drugs in the same class (PS-028).
- **Observation text** is shown again, and its source (typed or dictated-and-reviewed) is recorded correctly (PS-009, PS-032).
- **Valid photo roles.** Photos and every other event carry wire-valid roles (PS-010).
- **Collision-resistant casualty tags** `TAG-XXXX-XXXX` (PS-008).

### No fabricated data
- **Removed:** the fake "on-device Whisper" transcripts, the synthetic camera images, the simulated Kathmandu GPS stream, the fake Wi-Fi Direct service and the fake "delta update" dialog (PS-003, PS-016, PS-023, PS-037, PS-040).
- **Real replacements:** the device speech recogniser, the device camera and LocationManager fixes. Each shows a clear "unavailable" or "permission denied" state when it cannot run.
- **Search-area estimate** is computed from the patient's real last recorded location, its accuracy and its age (PS-022).
- **Local patient search** added (PS-022).

### Sync and offline
- **Paged sync:** at most 200 events or ~1 MB per page, in both directions (PS-018).
- **Automatic retry** with exponential backoff and jitter. Paired devices sync when they are seen on the network (PS-024).
- **Foreground service** keeps sync running in FIELD/EMERGENCY mode. DORMANT stops the server, UDP discovery, BLE and the service (PS-026).
- **Runtime permissions** with visible states, a Wi-Fi multicast lock, and Bluetooth adapter-state handling (PS-014, PS-030).
- **Malformed peer events** are rejected one at a time, and timestamps must be full RFC 3339 date-times (PS-019).

### Data
- **SQLite schema v2** with automatic migration from 1.1.3. Foreign keys are enforced, journaling is WAL, and inserts are atomic and idempotent (PS-036; see `docs/MIGRATIONS.md`).

### Toolchain
- **Android build:** Flutter 3.44.6 pinned in CI, AGP 8.11.1, Gradle 8.14.3, Kotlin 2.2.20, and `CardThemeData` (PS-013). The CI analyzer gate is now `flutter analyze`.
- **Node.js:** `engines` field (≥ 22.13), and `mesh_sync_endpoints.test.ts` added to `npm test`. The `lint`/`typecheck`/`build` scripts no longer print fake success (PS-038).

### Known limitations
See `qa-report/remaining-bugs.md`. In short:
- BLE is discovery only, so devices need a shared Wi-Fi or hotspot network.
- Hardware behaviour has not been verified on physical devices.
- The desktop (Electron) client still has a fixed node ID and does not sign events.
- Triage logic needs clinical review.

## 1.1.3
Audited baseline (`qa-report/`).
