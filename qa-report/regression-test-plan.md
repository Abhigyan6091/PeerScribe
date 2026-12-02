# Regression Test Plan

## Promote the probes

`qa-report/probes/*.dart` assert the **current buggy** behaviour. When fixing a bug:

1. Invert the matching probe's expectation.
2. Move it into `apps/android-flutter/test/`.
3. Keep `HttpOverrides.global = null`, because `flutter_test` otherwise fakes every HTTP call with a 400.

| Probe | Bug | Regression assertion after fix |
|---|---|---|
| P01 | PS-004 | Same-actor GREEN→RED projects `RED` |
| P02 | PS-007 | resolve → later triage projects the later category |
| P03 | PS-009 | Observation written by the dossier projects its text |
| P04/P05 | PS-005 | A widget test of the START form covers each branch (RR > 30, RR < 10, airway-repositioned, CRT > 2 s) |
| P06 | PS-010 | Every `ResponderRole` maps to a role that `validate()` accepts |
| P07/P08 | PS-011 | Role-less or unsigned events are rejected on ingest |
| P09 | PS-008 | Two stores with equal event counts produce different tags |
| P10/P14/P17 | PS-006 | Two fresh installs get distinct IDs. Two Dart instances exchange both outboxes |
| P11 | PS-003 | Distinct audio gives distinct output, or the feature reports unavailable |
| P12 | PS-001 | Beacon payload has no PIN |
| P13/P16 | PS-002 | A rogue beacon receives zero requests and the outbox is unchanged |
| P15 | PS-012 | "Generate code" after expiry allows a second pairing |
| P18 | PS-019 | Malformed timestamp rejected by `validate()`, and the list renders |

## New tests the project needs

1. **Build gate.** CI should also run `flutter analyze` and `flutter build apk` on current stable, so drift (PS-013) is caught.
2. **Widget tests** for `HomeScreen` and `CasualtyDossierScreen` at 360×800 and 411×891, asserting no `RenderFlex` overflow (PS-039).
3. **Two-instance Dart sync.** Refactor the `LanSyncService` / `DatabaseHelper` singletons so two instances can run in one test process with production defaults (no `setNodeId` or `setPairingPin` overrides).
4. **Chunked sync:** 1,000 events and 10 photos sync completely (PS-018).
5. **Retry:** a failed sync is retried automatically when the peer reappears (PS-024).
6. **`integration_test/` on a device:** create → triage → observe → restart → verify, with airplane mode on.
7. **Two-phone field drill**, following `docs/FIELD_DRILL_PROCEDURE.md`, with logcat capture. Required before any "BLE" or "mesh" claim.
8. **Permissions:** deny, then grant, then revoke each runtime permission. The UI must show the state (PS-014).
9. **Node `engines` field** plus a CI matrix, and add `mesh_sync_endpoints.test.ts` to `npm test` (PS-038).

## Pass/fail rule

A feature is PASS only when a test exercises the **shipped configuration**: production defaults, the real UI path, and, for hardware, a real device, with saved evidence.
