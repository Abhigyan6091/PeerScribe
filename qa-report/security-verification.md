# Security verification — v1.2.0

All results come from host tests running the production Dart classes. Real radio and OS behaviour is BLOCKED (no device).

| Threat / control | v1.1.3 | v1.2.0 | Verified by |
|---|---|---|---|
| Pairing secret disclosed over radio | PIN in BLE GATT beacon (P12) | Beacon `{v,id,p,ip}` only; legacy `pin` fields ignored on receipt | `hardware_services_test` (BLE group) |
| Nearby device pulls clinical data | Auto-pair + upload to any beacon (P13/P16) | Discovery never initiates sync with unknown devices | `discovery_regression_test` (0 requests), `two_node_sync_test` (unauthorized) |
| Identity spoofing between phones | Shared node ID | Node ID = SHA-256(Ed25519 pub)[:96 bits]; keys in Keystore-backed secure storage | `two_node_sync_test` identity |
| Event forgery / tampering | Unsigned; role optional | Ed25519 over canonical body; signer must match `actor_id`; gated events need a role with the capability | `two_node_sync_test` forged/tampered/participant (3/3 rejected) |
| Relay of unsigned third-party events | Accepted | Rejected (unsigned only from the authenticated direct author) | same |
| Online code guessing | 3-try lockout, but the PIN was leaked anyway | 40-bit code, 120 s, single use, 3 failures → 5 min lockout per IP and node; max 64 pending handshakes | `two_node_sync_test` (401×3, 429) |
| MITM during pairing | DH + PIN-bound HMAC | Same, plus identity keys HMAC-bound to the code, plus SAS shown on both screens | `two_node_sync_test` SAS + identity-pinned |
| Reconnection without re-pairing | Not possible (sessions in memory) | Signed reauth against the pinned key; timestamp skew ≤ 5 min | `two_node_sync_test` restart |
| Revocation | Not possible | `revoked=1` blocks reauth and live sessions on every request; remove deletes the pairing | `two_node_sync_test` revoke |
| Replay of sync requests | Nonce + timestamp | Unchanged (nonce set per session, 5 min skew) | `cross_platform_lan_sync_test` replay test |
| Forged acknowledgements | Transmitted-set check | Unchanged | `cross_platform_lan_sync_test` anti-forgery test |
| Transport confidentiality | AES-256-GCM per session | Unchanged; cleartext HTTP only carries ciphertext plus session headers | code review |
| Metadata leak `/sync/info` | IPs, outbox size, operation | `status,nodeId,platform,protocolVersion,port,requiresPairing` | `lan_sync_info_test` |
| Error detail leak | `e.toString()` in 500s | Generic `Internal error`; decrypt errors no longer echo details | code review |
| Sensitive data in logs | — | Kotlin logs only exception class names; Dart `print`s removed from discovery; rejected-event log holds IDs and reasons only (capped at 500) | `grep` of `lib/` and `MainActivity.kt` |
| Vault exposure on attach | Contacts included | Emergency contacts excluded unless explicitly requested; explicit confirm dialog | code review |
| Zeroization | Not reachable | Settings → Emergency wipe: radios stop, sessions and codes dropped, events/outbox/peers deleted + VACUUM, optional vault + key, identity rotated | `database_regression_test` wipe (DB part) |
| Release signing | Debug key | `key.properties` / CI secrets only | `build.gradle.kts`, CI workflows |
| Backup extraction | default `allowBackup` | `android:allowBackup="false"` | APK manifest |
| Public Nostr relays (TS) | Plaintext geohash tag | Keyed blind area tag; plaintext geohash absent from the serialized event | `npm test` (core-engine + benchmark) |

## Not verified / residual risk
- **Device-side storage:** Android Keystore behaviour of `flutter_secure_storage` on real devices, including key loss after an OS restore.
- **Role authority:** responder roles are self-declared (PS-034).
- **Desktop peers** don't sign events (PS-041). Their events are trusted only when they come directly from the authenticated desktop.
- **Nostr crypto (TS):** the secp256k1 code is not constant-time (PS-033). Android does not use it.
- **Denial of service** from a malicious paired peer (large valid bundles) is limited only by the 2 MB / 500-event caps per request.
