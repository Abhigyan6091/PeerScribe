# Two-device sync results — v1.2.0

## What was actually tested

**Two independent PeerScribe nodes in one host process.** The test is `apps/android-flutter/test/regression/two_node_sync_test.dart`, and each node has:
- its own SQLite file (sqflite FFI),
- its own Ed25519 identity,
- its own HTTP server bound to `0.0.0.0`, reached over loopback,
- the **production** classes: `LanSyncService`, `SyncManager`, `EventFactory` and `PatientRepository`, through dependency-injection constructors.

There are no test overrides of node ID, PIN or TTL. This is the same code path two phones run, minus the radio, Android OS and Wi-Fi.

**Not tested:** two physical phones. That run is BLOCKED; see `bluetooth-field-test.md`.

## Scenario results (brief §8 A–G plus security)

| Scenario | Result | Test |
|---|---|---|
| A. Device A creates a patient offline | PASS | `A/B/C/D/E…` |
| B. Device B creates another offline | PASS | same |
| C. Both reconnect (pair with code, sync) | PASS: A sent 1 and received 1 | same |
| D. Authorized updates synchronize both ways | PASS | same; `G…` (vitals after restart) |
| E. No duplicates on repeated sync | PASS: event counts unchanged, 0 received | same |
| F. Concurrent clinical changes retained and flagged | PASS: both nodes show CONFLICT GREEN vs RED, both assessments in history, 1 open flag, `divergencesFlagged ≥ 1`; a later causal re-triage supersedes | `F…` |
| G. Restart both and verify persistence | PASS: data persists; reconnect **without a code** via signed re-authentication | `G…` |
| Unique identities; stable across restart | PASS | `each installation has a unique identity…` |
| Unpaired device / no code / unknown expected peer | PASS: refused, 0 events transferred | `unauthorized devices…` |
| Direct `/sync/bundle` without session | PASS: HTTP 401 | same |
| Wrong code ×3 then lockout | PASS: 401, 401, 401, 429 | same |
| Code expiry, single use, third device pairs later | PASS | `pairing codes are on-demand…` |
| Same SAS on both sides | PASS | `both sides see the same SAS…` |
| Revoke: live session and reauth blocked; remove blocked | PASS | `revoking or removing…` |
| Forged (unsigned, third-party author), tampered signature, participant-role triage | PASS: 3/3 rejected, not stored, not acknowledged | `forged, tampered…` |
| 650-event outbox (paged, ≥ 4 rounds) | PASS: all 650 delivered, outbox empty | `large outboxes…` |
| Peer goes away mid-sync, comes back | PASS: outbox kept, delivered on retry | `interrupted sync…` |
| Authorized peer seen via BLE beacon → auto sync | PASS (beacon over the host's LAN IPv4) | `discovery_regression_test` |
| Rogue beacon → no request | PASS: 0 requests | `discovery_regression_test` |
| Android ↔ desktop (Electron peer process) | PASS: 11 cross-platform tests, incl. multi-hop with a signed event | `cross_platform_lan_sync_test.dart` |

Logs: `evidence/logs/v1.2/flutter_test_full.log`.

## Comparison with the v1.1.3 audit

- **Audit probe P17:** phone B's event never reached phone A (`received=0`).
- **Audit probe P16:** a rogue beacon obtained the allergy record.

Both scenarios now behave correctly in the tests above.
