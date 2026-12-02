# Offline-First Results

The app makes **no internet calls**. No code fetches remote URLs: Nostr and the backend are not used by Android, and the "delta update" check is local. So "offline" behaviour is mostly a question of local persistence and of the LAN sync queue.

| Check | Result | Evidence |
|---|---|---|
| Launches offline (airplane mode) | BLOCKED (no device) | Code has no network dependency at startup. `HttpServer.bind(0.0.0.0)` succeeds offline |
| Patient creation offline | PASS (host logic) | Local SQLite insert, no network (persistence_test) |
| Triage offline | PASS (storage) / FAIL (clinical logic) | PS-004, PS-005 |
| Vitals offline | NOT IMPLEMENTED | PS-017 |
| Observations offline | PASS (storage) / FAIL (display) | PS-009 |
| Local data persists after restart | PASS (host) | `persistence_test.dart` close/reopen tests pass |
| Updates enter the sync queue | PASS (host) | Every `insertEvent` also inserts into `outbox` (`lan_sync_info_test`) |
| Pending updates sync when connectivity returns | **FAIL (code)** | No connectivity listener or retry timer. Requires manual SYNC NOW, or a peer's *first* BLE sighting (PS-024) |
| No duplicates after re-sync | PASS (host) | `ingestBundle` duplicate check plus primary key; P17 shows phone B got A's event once |
| Failed sync retries correctly | **FAIL (code)** | `retry_count` incremented but never acted on. Oversize bundles fail forever (PS-018) |
| Zero-infrastructure sync (no Wi-Fi AP, no hotspot) | **FAIL (code)** | Data path is IP/HTTP only. BLE carries no data. Beacon IP is `127.0.0.1` with no network (PS-015). Wi-Fi Direct not implemented (PS-040) |

**Net:** local-first storage works. Offline *propagation* only works when the devices share an IP network and someone presses SYNC.
