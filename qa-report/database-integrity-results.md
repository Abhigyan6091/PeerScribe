# Database and Data Integrity Results

**Store:** sqflite, file `peerscribe_tactical.db`. Tables: `events` (append-only, PK `event_id`), `outbox` (FK to events), `operations`, `personal_profile` (AES-GCM ciphertext), and `peers` (unused).

Host tests use `sqflite_common_ffi` on Windows. On-device sqflite (Android SQLite, WAL behaviour) was **not** exercised.

| Check | Result | Evidence |
|---|---|---|
| Create / read | PASS (host) | persistence_test |
| Update | N/A by design | Append-only. There is no correction or amend event type in the UI |
| Delete | NOT IMPLEMENTED (UI) | Only bulk wipe helpers exist, and they are not connected (PS-021) |
| Force stop / restart | PASS (host) | Close/reopen tests. On-device force-stop is BLOCKED |
| Duplicate records | PASS | Pre-check plus PK plus `ConflictAlgorithm.abort` |
| Duplicate *patients* (logical) | **FAIL** | Same `TAG-xxxx` across devices (PS-008) |
| Concurrent writes | Risk (code) | `insertEvent` check-then-insert is not atomic. Two writers race; the loser throws rather than returning `false`. `ingestBundle` catches this as "rejected" |
| Foreign-key integrity | **FAIL (code)** | `PRAGMA foreign_keys` never enabled, so `ON DELETE CASCADE` is inert (PS-036) |
| Invalid records from peers | Partial | `validate()` checks required fields. `fromMap` uses hard `as int` / `as String` casts, so a wrong type throws and the whole bundle returns 500 instead of rejecting one event |
| Missing payload fields | **FAIL** | No per-type payload validation. Wrong keys accepted silently (P03 shows the dossier itself writes the wrong key) |
| Malformed timestamps | **FAIL** | Date-only timestamp accepted, then UI RangeError (P18, PS-019) |
| Interrupted writes | PASS (design) | Event plus outbox insert in one transaction |
| WAL | NOT TESTED | No explicit journal mode set; Android default applies |
| UI shows DB state, not memory | PASS (design) / FAIL (projection) | Screens re-read SQLite on every refresh. Projection bugs (PS-004/007/009) misrepresent what is stored |
| Consistency between screens | PASS (design) | Both screens use the same `ProjectedPatient.project` |
| Outbox growth | Risk | Received events are re-enqueued for relay and stay until some peer acks. No size cap |
| Personal vault isolation | PASS (host) | `wipeOperationalData` leaves `personal_profile` intact (persistence_test) |
