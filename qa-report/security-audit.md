# Security Audit

Scope: code review, plus host probes against the real Dart sync code and the repo's Node LAN peer. No destructive tests were run, and no real patient data was used: probe data is synthetic, in temp directories.

| Area | Finding | Severity | Ref |
|---|---|---|---|
| Pairing secret | PIN advertised in a readable BLE GATT characteristic | Critical | PS-001, P12 |
| Peer trust | Auto-pair and upload to any beacon's IP; attacker acks clear the outbox | Critical | PS-002, P16 |
| Device identity | No long-term keys; constant node ID; no key pinning | Critical | PS-006 |
| Event authenticity | **No Ed25519 (or any) signatures on Android events.** Role-less events bypass RBAC | High | PS-011, P07/P08 |
| Ed25519 (TS) | Present in `core-engine/identity/crypto.ts`; not used by Android | Info | inventory |
| Transport encryption | X25519 + HKDF-SHA256 + AES-256-GCM per session; HMAC mutual proofs; constant-time compare; nonce replay and clock-skew checks | Adequate design | `lan_sync_service.dart` |
| HKDF implementation | Single-block expand (fine for 32-byte keys) | Info | — |
| Cleartext | `usesCleartextTraffic=true`; HTTP headers and metadata unencrypted (bundle body is encrypted) | Low | PS-035 |
| Info leak | `/sync/info` unauthenticated (node ID, IPs, outbox count, operation ID); error bodies echo exceptions | Low | PS-035 |
| Private key storage | Vault master key in `flutter_secure_storage` (Android Keystore-backed); fail-closed on read/verify errors | Good | `vault_key_storage.dart` |
| Vault isolation | Profile table excluded from operational wipe (tested) | Good | persistence_test |
| Vault exposure | Snapshot attaches blood group, allergies, conditions **and emergency contacts** as a plaintext event payload that then syncs to every peer | Medium | `generateEmergencySnapshot` |
| Session keys at rest | Kept in memory only (good for secrecy; bad for UX) | Info | PS-025 |
| Logs | Kotlin logs contain no clinical payloads; `print` in mDNS is benign. Not verified with logcat | Info | — |
| Emergency zeroization | Not reachable from UI; no in-memory key scrub on Android | Medium | PS-021 |
| Nostr / public relays | Android never talks to Nostr. TS gateway encrypts content (ChaCha20-Poly1305) but leaks the geohash tag; secp256k1 not constant-time | Medium (TS) | PS-033 |
| Plaintext clinical data to public relays | **Not observed.** The Android client has no relay path. The TS path encrypts content | — | — |
| Input validation | Size caps (2 MB, 500 events). Type casts throw. Weak timestamp validation | Medium | PS-019 |
| Radio silence | DORMANT leaves server, UDP and BLE active | Medium | PS-026 |
| Release signing | Debug key | Medium | PS-031 |
| DoS | Pairing lockout is per node ID (client-chosen) plus per IP; `_pendingHandshakes` map has no size cap (unauthenticated memory growth) | Low | — |
| Fabricated clinical content | ASR text and photos synthetic, presented as real | Critical (safety) | PS-003, PS-016 |
