# Remaining bugs and limitations — v1.2.0

These are the items that are **not** fully fixed, with a justification for each. None of them is hidden by the UI: the app, README and CHANGELOG describe each one.

## Open from the v1.1.3 audit

| ID | Original sev | Current sev | Status | Justification / what remains |
|---|---|---|---|---|
| PS-015 | High | **Medium (limitation)** | Not implemented | Clinical data is still exchanged only over LAN (Wi-Fi or hotspot). BLE carries discovery beacons only. A BLE GATT data transport (write/notify characteristics, MTU negotiation, chunking, reassembly) cannot be verified without two physical phones, so it was deliberately **not** shipped as untested code, as the brief requires ("document the limitation rather than simulating success"). The misleading "BLE mesh" claims were removed from the README, the UI labels Bluetooth as "discovery", and the data path is secure. Needed for zero-infrastructure use: either BLE GATT transport or Wi-Fi Direct, each followed by the two-phone field test. |
| PS-028 | Medium | Low | Partial | Same-class allergy matching is implemented. Cross-class reactivity (for example penicillin → cephalosporin) is intentionally excluded because it needs clinical judgement. The drug-class tables need pharmacist review. |
| PS-030 | Medium | Low | Partial | MulticastLock is now acquired. Discovery is still JSON over UDP on 5353/4325, not RFC 6762 DNS-SD, so it interoperates only with PeerScribe nodes; this is now documented. Reliability on real Android Wi-Fi has not been verified. |
| PS-033 | Medium | Low | Partial | The geohash is blinded. The TypeScript Nostr gateway still uses hand-rolled BigInt secp256k1 math, which is not constant-time; replacing it means adding a vetted library such as `@noble/secp256k1`. The Android app has no Nostr code, so this affects only the Node packages. |
| PS-034 | Low | Low | Partial | The responder role is self-declared on each device. It is now persisted, enforced before writing, and signed into every event, so it is attributable. There is still no credential authority to prove a responder's qualification offline; that would need an operation-level role certificate issued by a coordinator key. |

## Newly identified during the v1.2 work

| ID | Sev | Description | Recommendation |
|---|---|---|---|
| PS-041 | Medium | **Desktop (Electron) client still has a fixed node ID** (`node_desktop_electron`) and does not sign events. Android accepts its events only as directly authored by the authenticated desktop peer, and rejects them when another node relays them. | Port `NodeIdentity` and event signing to `apps/desktop-electron`. |
| PS-042 | Medium | **Outbox entries are removed after the first peer acknowledges them.** Propagation to third devices then depends on that peer relaying (store-and-forward). With three or more phones, an event reaches others only through relays, not directly. | Track acknowledgement per peer (outbox × peer) so each authorized peer receives every event directly when it meets the author. |
| PS-043 | Low | **Unsigned v1.1.3 events cannot be relayed** between v1.2 phones (by design, PS-011). | Documented in `docs/MIGRATIONS.md`: sync each 1.1.3 device directly before upgrading it. |
| PS-044 | Low | **Peers on the old protocol re-pair after restarts.** The desktop peer does not pin identity keys, so it must be paired with a new code after either side restarts. | Resolved by PS-041. |
| PS-045 | Info | **Camera and speech plugins** (`image_picker`, `speech_to_text`) depend on the device's camera app and speech service. Offline speech recognition needs the device's offline language pack. | Covered in the field test plan. |

## Verification still BLOCKED (no physical device in this environment)

None of the following has real evidence yet. Each is listed in `bluetooth-field-test.md` with steps:
- Permissions
- BLE advertise/scan/GATT read
- Foreground service and background sync
- Multicast discovery on Wi-Fi
- Camera, speech and location
- Release-signed install
- Battery behaviour

## Acceptance criteria status

| Criterion | Status |
|---|---|
| All 40 bugs fixed or documented with justification | Met (this file plus `fixed-bugs.md`) |
| 7 critical bugs fixed and independently verified | 6 verified by host tests. PS-003 is fixed in code (fake removed), but real speech input needs a device |
| No unauthorized clinical data access in tested scenarios | Met (host: rogue beacon, unpaired, wrong code, revoked, forged) |
| Unique persistent identity per install | Met (host) |
| Collision-resistant patient identifiers | Met |
| Triage projection and conflict handling correct | Met (host); clinical review still required |
| No fabricated clinical information | Met (simulators removed) |
| Database persistence and recovery verified | Met (host sqflite_ffi); on-device WAL not verified |
| Bluetooth pairing and authorization verified | Pairing and authorization verified over LAN. BLE on-air: BLOCKED |
| Bluetooth tested on actual devices | **Not met: BLOCKED** |
| Phone-to-phone sync works | Met between two real Dart nodes over loopback; on two phones: BLOCKED |
| Offline sync and retry work | Met (host) |
| Analyzer reports no errors | Met (0 issues) |
| Tests pass without weakened assertions | Met. Changed assertions are listed in `regression-results.md` with reasons |
| Debug APK builds | Met |
| Release APK builds when signing is configured | Unsigned release build result in `android-build-results.md`; no keystore available here |
| No known critical/high bugs remain | Not met for verification: PS-015 (downgraded to Medium limitation) and all hardware items remain unverified |
