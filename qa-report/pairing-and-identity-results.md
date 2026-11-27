# Pairing, PIN and Device Identity Results

## Mechanism actually implemented (Android ↔ any LAN peer)

This is **not** Android Bluetooth bonding, and **not** Noise XX on Android. It is a custom HTTP handshake in `lan_sync_service.dart`:

1. `POST /api/v1/sync/pair-init`: the client sends its node ID, an ephemeral X25519 public key and a nonce. The server replies with its own ephemeral key, a nonce and a `handshake_id`.
2. Both sides compute X25519 → HKDF-SHA256 keys, with the PIN mixed into the HKDF `info`.
3. `POST /api/v1/sync/pair-confirm`: the client sends an HMAC proof and gets back the server's HMAC proof plus a `session_id`.
4. Later bundles are AES-256-GCM encrypted with the session key, and carry session/token/nonce/timestamp headers checked for replay and clock skew.

Safeguards in code: PIN TTL 60 s, single use, 3 failures lead to a 5-minute lockout per node ID and per IP, a 60 s handshake TTL, nonce-replay protection and a 5-minute clock-skew limit.

There are **no long-term device keys**. Identity is just a node-ID string (and it is the same on every phone), so a peer cannot be recognised again after a restart.

## Results

| Scenario | Result | Evidence |
|---|---|---|
| Pairing without PIN | PASS (rejected) | `syncWithPeer` refuses an unpaired peer without a PIN; `/pair` plaintext route returns 400 |
| Valid PIN, within 60 s | PASS (logic) | Existing `cross_platform_lan_sync_test.dart` (with a 300 s PIN) |
| Valid PIN, using the production default after 60 s | **FAIL** | P15: PIN `""`, HTTP 401 "window is closed" |
| Invalid PIN | PASS (logic) | HMAC proof mismatch returns 401 (existing tests) |
| Empty PIN | PASS (UI guard in code) | Dialog requires PIN for PAIR; BLOCKED on device |
| Repeated wrong PIN | PASS (code) | Lockout after 3 failures (per node ID and per IP) |
| Lockout bypass | **Weakness** | Lockout keyed on a client-chosen node ID; per-IP limit still applies |
| Cancel pairing | BLOCKED | No cancel during pairing: the CLOSE button is disabled while `isSyncing`; there is a 5 s timeout |
| Disconnect paired device | **NOT IMPLEMENTED** | No UI or API |
| Remove paired device | **NOT IMPLEMENTED** | `peers` table and `deletePeer` unused (PS-025) |
| Reconnect after removal | NOT IMPLEMENTED | — |
| Unauthorized device communicates | **FAIL** | Any device that reads the BLE beacon learns the PIN (P12), and the app itself auto-pairs with any beacon (P13, P16) |
| Restart app after pairing | **FAIL (code)** | Sessions are in memory only; pairing lost. A new PIN needs another restart of the *host* |
| Restart device after pairing | FAIL (code) | Same as above |
| Second device pairs with the same host | **FAIL** | PIN consumed after first success; no regenerate UI (P15, PS-012) |
| Distinct device identity | **FAIL** | `node_mobile_flutter` on every install (P10, PS-006) |
| SAS (short authentication string) confirmation | **NOT USED** | `sas` is computed and returned but never shown in the UI |

## Does removing a device revoke it?

There is no removal function to test. The only revocation in practice is:
- a 24 h session expiry, or
- restarting the host app (which wipes `_activeSessions`).

Neither is user-controlled per device.
