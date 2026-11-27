# CRDT and Synchronization Results

## What Android actually does

There is no CRDT document on Android. The sync model is:

- An event log, merged by set union keyed on `event_id`.
- A deterministic projection that sorts events by `(lamport, actorId, eventId)`.
- A semantic analyzer that runs on ingest.

The `VectorClock` class exists but is **never used** by production code. Lamport values are `allEvents.length + 1` (not `max(received) + 1`), and `actorId` is the same on every phone.

The CRDT and vector-clock implementations under `packages/core-engine` (TypeScript) are tested (104 Node tests pass), but they are not part of the Android app.

## Requested scenario

Device A creates a patient; B receives it; both edit it while disconnected; then they reconnect.

| Step | Result | Evidence |
|---|---|---|
| A creates patient, B receives | **FAIL phone↔phone** (works phone↔desktop) | With identical node IDs, the server side returns no events (P17). mDNS ignores the other phone (P14). Phone→desktop delivery works (existing cross-platform tests) |
| Both update offline, reconnect, both updates retained | PASS (set union) where delivery happens | Events are never overwritten; union by `event_id` |
| Vector clocks detect concurrency | **FAIL** | Not used. Per-patient "vector clock" is keyed by the shared actor ID, so it collapses to one counter |
| Convergence | Partial | Same event set gives the same projection (deterministic sort). But the tie-break on `actorId` is meaningless when all IDs are equal, and falls to a random UUID |
| Duplicate events prevented | PASS | `getEventById` before insert |
| Clinical conflicts detected | Partial | A peer's differing triage is flagged, but **any** difference is flagged, including causally-later updates (PS-027) |
| RED vs GREEN triggers human review | Partial | A peer RED vs local GREEN gives severity CRITICAL plus a `DIVERGENCE_ACKNOWLEDGED` event and a RESOLVE banner. But a *local* GREEN→RED makes the patient UNASSESSED with **no** banner (P01) |
| No critical update silently disappears | **FAIL** | After one resolution, later triage is ignored (P02). Observation text vanishes from the view (P03). Default-role photos rejected by peers (P06) |

**Mathematical convergence ≠ clinical correctness.** Here even convergence is undermined by the shared identity, and the projection's divergence rule produces clinically wrong states (UNASSESSED for a known-RED patient).
