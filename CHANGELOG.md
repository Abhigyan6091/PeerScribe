# Changelog

## 1.3.1 — 2026-12-03

### Changed (requested)
- **Open responder network: no team codes.** The internet gateway now shares every record with **every PeerScribe medical responder and coordinator** online. The team key, team code and "Join team" are removed.
  - Records are encrypted with one key built into the app.
  - **Privacy trade-off:** this hides records from people browsing the relays, but anyone with the PeerScribe app can read them. This is stated in Settings → Internet sync.
  - Signatures still prevent forged or altered records.
- **Internet sync triggers:**
  1. **New entry:** every new record (created here, or received from a nearby phone) is uploaded within about 1 s. Phones that are online receive it live.
  2. **Every 2 minutes:** a full internet sync uploads anything pending and fetches anything missed.
  3. **Internet coming back:** relays that are down are retried every 30 s. On reconnect, pending records upload and missed records download.
  4. **App opened:** when the app comes back to the screen, it syncs with nearby phones and the internet at once.
  5. **Manual:** "Sync all now" (Database Sync) and "Sync with internet now" (Settings).
- **LAN sync:** phones no longer exchange team keys. Phones on 1.3.0 still sync with 1.3.1, but internet uploads made by a 1.3.0 phone under its old team key cannot be read by 1.3.1.

### Fixed
- **Late relay messages:** a relay message arriving just after internet sync stopped (DORMANT, setting off) no longer raises an error.

## 1.3.0 — 2026-12-03

### Added (requested)
- **Internet gateway.** Any phone with internet (mobile data or Wi-Fi) automatically uploads the team's records and downloads every record the team uploaded, then passes them on to nearby phones.
  - A casualty created on a phone with no internet reaches the whole medical team once any phone that holds it gets online.
  - It uses Nostr relays (`relay.damus.io`, `nos.lol`, `relay.primal.net`), so there is no server to run and no account.
  - Records are compressed and encrypted with AES-256-GCM using a team key. Relays see only ciphertext, a random per-device key and a non-reversible team tag.
  - Each record keeps its Ed25519 signature and is verified again on download.
  - **Team key:** each phone creates one, and phones that meet share theirs automatically and agree on one (no codes). A member far away can join with **Settings → Internet sync → Copy team code / Join team**.
  - **Text before photos.** Photos upload last, in parts. Photos above ~1.5 MB stay phone-to-phone only.
  - It can be switched off in Settings, and is off in DORMANT mode.
- **Immediate sync.** A new record (created here, or received and to be passed on) is sent to nearby phones within about 2 s. A phone that comes into range is synced at once.
  - The periodic auto sync now runs every **15 s** (was 30 s).

### Fixed
- **Multi-hop delivery was unreliable.** A phone forgot a record as soon as any one neighbour acknowledged it. If the record was offered back to the phone it came from, it stopped there and never reached the next phones (E → D → C → B → A). It also reached only one neighbour, not all of them.
  - Phones now swap a short summary of what they hold ("have", a few bytes per author phone), then send exactly what the other side lacks.
  - Every record reaches every phone, is never sent back to a phone that has it, and is never sent twice to the same phone.
  - Older phones (1.2.x) and the desktop keep working with the previous exchange.
- **Errors after shutdown.** Device sightings and scheduled syncs no longer raise errors when networking stops or the database closes (DORMANT, emergency wipe).

### Database
- **Schema v4:** new tables `gateway_sent` and `kv`. See `docs/MIGRATIONS.md`.

## 1.2.3 — 2026-12-02 (after the second two-phone field test)

### Fixed
- **Auto sync kept failing** with `CONNECT_FAILED, connect timeout` and "device not reachable". The field log showed 140+ failed attempts to devices last synced 4 days ago.
  - Only devices heard in the last 90 s are dialled, and only with the Bluetooth address from their latest beacon. Android rotates these addresses, so stored ones point at nobody. Each such attempt also used to block the radio for 15 s, delaying the phone that was really nearby.
  - Over Bluetooth only one phone of a pair dials (the smaller node id). The other dials only if the pair has not synced for 75 s. Both phones dialling at once made Android time both connections out.
  - One Bluetooth connection at a time.
  - Android's first-attempt GATT failure (status 133) is retried automatically, up to 3 attempts within the 15 s limit.
  - A Bluetooth request with no reply drops the half-open link so the next try starts clean.
- **Failed-attempt counters** are cleared when a device comes back into range or syncs from its side. Devices that are away show "Not nearby" instead of a growing error count. **Sync all now** only tries nearby devices.

### Changed (requested)
- **All times are shown in the phone's local time** (for example IST in Chhattisgarh), 12-hour with AM/PM, instead of UTC.
  - Records are still stored and synced in UTC, so every phone agrees on order.

## 1.2.1 — 2026-11-28 (after the first two-phone field test)

### Fixed
- **Phones advertised their mobile-data address.** That address can't be reached from nearby phones, which caused "Could not reach the device" in the field. Only Wi-Fi/hotspot/Ethernet addresses are now advertised, and UDP discovery uses the sender's real source address.
- **Red crash screen (`_dependents.isEmpty`)** when closing dialogs. Dialogs now own and dispose their text controllers.
- **Dropped Bluetooth link mid-transfer.** It now fails the sync cleanly and keeps the outbox, instead of raising an unhandled error.

### Changed (requested)
- **No pairing codes between phones.** Nearby PeerScribe phones connect automatically. Each side proves possession of its Ed25519 device key, and the key is pinned on first contact, so the same node ID can't later be impersonated.
  - New settings: **Auto-connect** (default on), **Block/Unblock**, and **Allow & connect** for when auto-connect is off.
  - The legacy code pairing remains only for desktop 1.1.x.
- **Clinical data can now travel over Bluetooth.** A new BLE GATT data link (request `0x5055`, response `0x5056`) carries 9-byte-header framing, MTU up to 517, one outstanding request per device and paged bundles (60 events / 150 KB).
  - Wi-Fi/hotspot is used when both phones share a network; otherwise Bluetooth.
- **Devices & Sync screen** shows this phone's Wi-Fi/Bluetooth state, nearby and known devices with their route, and a sync log with sent/received counts and Bluetooth frame/byte counters.
- **SQLite schema v3:** `peers.ble_address`.

### Security note
With auto-connect on, any phone running PeerScribe within range receives the casualty records. This reverses the v1.2.0 decision for PS-002, at the product owner's request. Events remain signed and verified, bundles stay AES-256-GCM encrypted, and blocking is enforced on live sessions.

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
