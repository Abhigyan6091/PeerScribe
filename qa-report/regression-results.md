# Regression results — v1.2.0

Run on 2026-11-28 on the audit host. Logs are in `evidence/logs/v1.2/`.

| Suite | Command | Result | Log |
|---|---|---|---|
| Dart analyzer | `flutter analyze` | **0 issues** | `flutter_analyze.log` |
| Flutter unit / widget / regression | `flutter test` | **101 / 101 passed** | `flutter_test_full.log` |
| Flutter on-device integration | `flutter test integration_test/` | **BLOCKED**: test written, no device | `integration_test/app_flow_test.dart` |
| Node all | `npm test` (Node 26.13) | **111 / 111 passed** (was 104 + 7 orphaned) | `npm_test.log` |
| Protocol | `npm run test:protocol` | **8 / 8 passed** | `npm_protocol_electron.log` |
| Electron | `npm run test:electron` | **33 / 33 passed** | `npm_protocol_electron.log` |
| Debug APK | `flutter build apk --debug` | Built | `flutter_build_apk_debug.log` |
| Release APK (unsigned) | `flutter build apk --release` | Built, unsigned | `flutter_build_apk_release.log` |

## Flutter test inventory (101)

| File | Tests | Covers |
|---|---|---|
| `test/regression/clinical_regression_test.dart` | 21 | PS-004/005/007/008/009/010/019/022/027/028/029; audit probes P01–P06, P09, P18 inverted |
| `test/regression/two_node_sync_test.dart` | 11 | PS-002/006/011/012/018/024/025 and scenarios A–G (two real nodes) |
| `test/regression/database_regression_test.dart` | 8 | v1→v2 migration, FK, WAL, concurrency, paging, corruption, restart, RBAC, wipe (PS-021/034/036) |
| `test/regression/discovery_regression_test.dart` | 4 | rogue beacon (P13/P16 inverted), authorized auto-sync, DORMANT, backoff (PS-002/024/026) |
| `test/widget/screens_test.dart` | 4 | Home + search, dossier at 360 dp with conflict banner, triage validation, airway branch (PS-005/022/039) |
| `test/hardware_services_test.dart` | 13 | BLE beacon/status, geohash, fix parsing, no simulated fallback, search estimate, photo payload (PS-001/014/016/022/023) |
| `test/cross_platform_lan_sync_test.dart` | 11 | Dart ↔ Electron sync, replay, forged acks, durability, DTN multi-hop |
| `test/persistence_test.dart` | 10 | SQLite durability, vault crypto |
| `test/event_model_test.dart` | 6 | schema, RBAC, divergence lifecycle |
| `test/lan_sync_info_test.dart` | 6 | server routes, minimal `/sync/info` (PS-035) |
| `test/triage_engine_test.dart` | 6 | START engine |
| `test/app_info_test.dart` | 1 | version consistency (PS-037) |

## Assertions that changed in pre-existing tests, and why

No assertion was relaxed to make a test pass. Every change below either reflects deliberately fixed behaviour or replaces a test of removed fake functionality.

| Test | Old assertion | New assertion | Reason |
|---|---|---|---|
| `event_model_test` divergence lifecycle | `activeTriage == 'UNASSESSED'` while conflicting | `activeTriage == 'CONFLICT'` **plus** exactly one open resolvable flag | v1.1 displayed a disputed RED casualty as grey/unassessed. The new state is explicit, sorted first, and always resolvable (PS-004). Stricter, not weaker |
| `lan_sync_info_test` `/sync/info` | `outboxCount` int, `ipAddresses` list, `appVersion == '1.0.0'` | those keys must be **absent** | PS-035 (information disclosure) |
| `cross_platform_lan_sync_test` DTN multi-hop | relays an unsigned event | relays an **Ed25519-signed** event | PS-011: unsigned events relayed by a third party are now rejected. The test still proves A → B → C relay, under the new security model |
| `hardware_services_test` (rewritten) | asserted fake Whisper transcripts, synthetic photos, simulated GPS duty cycle, Wi-Fi P2P mock | asserts real-service contracts and that **no data is fabricated** when hardware is unavailable | the fake features were removed (PS-003/016/023/040). Geohash and particle-filter tests kept |
| `test/delta_update_test.dart` | asserted `currentVersion == '1.0.0'` | file removed; replaced by `app_info_test` | fake delta-update feature removed (PS-037) |

One analyzer error-message string was kept byte-compatible ("occurred_at_utc must be a valid ISO-8601 string") so the existing validation test is unchanged.

## Audit probes

`qa-report/probes/*.dart` were written against v1.1.3 APIs and asserted the buggy behaviour. Several of those APIs no longer exist (e.g. `OfflineWhisperService`), so the probes are kept only as historical evidence of the audit. Their inverted, passing counterparts live in `test/regression/`.
