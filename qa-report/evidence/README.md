# Evidence

## logs/
| File | What |
|---|---|
| `flutter_version.txt` | Toolchain used (Flutter 3.44.6 / Dart 3.12.2) |
| `flutter_pub_get.log` | Dependency resolution (ok) |
| `flutter_analyze.log` | 1 error (`CardTheme`, theme.dart:33), 18 infos |
| `flutter_test.log` | 53/53 existing Flutter tests pass |
| `flutter_integration_test.log` | No `integration_test/` directory exists |
| `flutter_build_apk_debug.log` | APK build failure (AGP 8.5.0 < 8.6.0) |
| `npm_test.log`, `npm_test_protocol.log`, `npm_test_electron.log`, `mesh_sync_endpoints.log` | Node suites on Node 26.13.0, all pass |
| `node_version_used.txt` | v26.13.0 |
| `env_failures/` | Same Node suites failing to *start* on Node 20.19 and 23.0 (environment, PS-038) |
| `audit_probes.log` | QA probes P01–P15, P18 (all confirm bugs) |
| `sync_exfil_probes.log` | QA probes P16–P17: rogue-beacon data exfiltration; same-ID sync failure |

## screenshots/, test-recordings/
**Empty.** No Android device was attached and the APK could not be built, so no screenshots or recordings exist. None were fabricated.
