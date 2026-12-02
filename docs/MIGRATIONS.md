# Database and protocol migrations

## Android SQLite schema

| Version | App | Change |
|---|---|---|
| 1 | ≤ 1.1.3 | `events`, `outbox`, `operations`, `personal_profile`, `peers` (unused) |
| 2 | 1.2.0 | `peers` gains `identity_public_key`, `authorized_at_utc`, `revoked`, `last_sync_utc`, `retry_count`, `next_retry_utc`; index `idx_events_actor(actor_id, actor_sequence)`; legacy session-secret columns are nulled (secrets are never persisted) |

Implementation: `DatabaseHelper._migrateV1toV2` in `apps/android-flutter/lib/core/storage/database_helper.dart`. It runs automatically through sqflite's `onUpgrade` the first time 1.2.0 opens an existing database. It is additive and idempotent: it checks `PRAGMA table_info` before each `ALTER TABLE`, and no existing rows are removed.

Per-connection settings applied from 1.2.0 (`onConfigure`):
- `PRAGMA foreign_keys = ON`. The `outbox → events ON DELETE CASCADE` relation is now enforced.
- `PRAGMA journal_mode = WAL`.

Regression test: `test/regression/database_regression_test.dart` → *migrates an existing v1 (1.1.3) database to v2 without losing data*.

### Data written by 1.1.3

- **Events** stay valid and readable. Their `actor_id` is the old shared value `node_mobile_flutter`, and they have no signatures.
- **Old observations** stored their text under `payload.observation`; the 1.2.0 projection reads `text`, then `observation`, then `note`.
- **Old casualty tags** (`TAG-1000`…) are kept as they are. New tags use `TAG-XXXX-XXXX`.
- **Sync:** unsigned 1.1.3 events are accepted by 1.2.0 peers only when the authenticated peer that sends them is also their author. Old events that a 1.2.0 phone relays onwards are therefore rejected by the next 1.2.0 phone. Sync each 1.1.3 device directly before upgrading it.

## Wire protocol (event schema stays `schema_version: 1`)

1.2.0 changes are backward-compatible additions to `packages/protocol/schemas/event.schema.json`:

- **`signature`** (optional object): `{alg: "Ed25519", public_key, sig}` over `"PeerScribe-Event-v1\n" + canonical JSON` of all other event fields. Canonical JSON means keys sorted recursively, no whitespace, and integral numbers written without a fraction. `actor_id` must equal `node_` + the first 24 hex characters of SHA-256(public_key).
- **`origin_node_id`** (optional): set by desktop relays and not covered by the signature.
- **New `event_type` values:** `PATIENT_UPDATED` and `PHOTO_ATTACHED`. `PHOTO_ATTACHED` was already produced and validated by v1.1, but was missing from the JSON schema.
- **Capabilities:** `LOCATION_OBSERVED` and `PATIENT_UPDATED` require `RECORD_OBSERVATION`; `ALLERGY_RECORDED` requires `RECORD_INJURY`. This applies in both the Dart and the TypeScript validators.

## LAN sync protocol (`/api/v1/sync/*`)

- **`pair-init` / `pair-confirm`:** v1 fields are unchanged, so desktop 1.1.x still pairs. Android 1.2.0 adds the optional `client_identity_pub`/`server_identity_pub` and `client_identity_proof`/`server_identity_proof` fields. They bind each Ed25519 identity key to the pairing code through the HKDF confirm key.
- **New `POST /api/v1/sync/reauth`:** signature-based session for already-authorized peers that have a pinned key. No pairing code is needed.
- **`POST /api/v1/sync/bundle`:** the response adds `has_more` and `rejected_count`. Clients send and receive bounded pages of at most 200 events or ~1 MB of raw JSON.
- **`GET /api/v1/sync/info`:** now returns only `status`, `nodeId`, `platform`, `protocolVersion`, `port` and `requiresPairing`.
