# Feature verification matrix — v1.2.0

Result values:
- **PASS (host):** verified by automated tests running production code on Windows (sqflite FFI, real sockets).
- **BUILD:** compiles into the APK; behaviour not observed.
- **BLOCKED:** needs a physical device.
- **NOT IMPLEMENTED:** the feature does not exist.

| Feature | Implemented | Tested | Result | Evidence |
|---|---|---|---|---|
| App launch / bootstrap (DB → identity → settings → network) | Yes | Integration test written | BLOCKED | `integration_test/app_flow_test.dart` |
| Unique device identity | Yes | Yes | PASS (host) | `two_node_sync_test` |
| Patient creation (collision-resistant tag) | Yes | Yes | PASS (host) | `clinical_regression_test`, `widget/screens_test` |
| Patient details edit (`PATIENT_UPDATED`) | Yes | Code | BUILD | `casualty_dossier.dart` DETAILS |
| Patient delete | No (append-only by design) | — | NOT IMPLEMENTED | Emergency wipe deletes everything |
| START triage form (RR, airway, CRT, mental status) | Yes | Yes | PASS (host) | `widget/screens_test`, `clinical_regression_test` |
| JumpSTART | Yes | Yes | PASS (host) | `clinical_regression_test` |
| Triage history | Yes | Yes | PASS (host) | `two_node_sync_test` F |
| Conflict detection and resolution | Yes | Yes | PASS (host) | `clinical_regression_test`, `two_node_sync_test` F, `widget/screens_test` banner |
| Vital signs entry + history | Yes | Yes | PASS (host) | `widget/screens_test` (HR 120 shown), `two_node_sync_test` G |
| Allergy / injury entry | Yes | Yes | PASS (host) | `widget/screens_test` (Penicillin) |
| Clinical observations (text shown, provenance) | Yes | Yes | PASS (host) | `clinical_regression_test` P03 |
| Speech-to-text dictation | Yes (platform recognizer) | No | BLOCKED | needs mic + recognizer |
| Medication + allergy conflict | Yes | Yes (logic) | PASS (host) | `clinical_regression_test` allergy |
| Wound photo (device camera) | Yes | Payload only | BLOCKED | `hardware_services_test` payload |
| Record location | Yes | Parsing only | BLOCKED | `hardware_services_test` |
| Search-area estimate from real fix | Yes | Yes | PASS (host) | `hardware_services_test` |
| Patient search | Yes | Yes | PASS (host) | `widget/screens_test`, `clinical_regression_test` |
| Personal health profile (encrypted) | Yes | Vault crypto | PASS (host) / UI BLOCKED | `persistence_test` |
| Emergency vault snapshot | Yes | Code | BUILD | `casualty_dossier.dart` VAULT |
| Emergency wipe | Yes | DB part | PASS (host) | `database_regression_test` |
| Settings: role, permissions, about | Yes | Code | BUILD | `settings_screen.dart` |
| Runtime permissions | Yes | Status mapping | BLOCKED | `hardware_services_test` |
| Pairing with code + SAS | Yes | Yes | PASS (host) | `two_node_sync_test` |
| Unpair / revoke | Yes | Yes | PASS (host) | `two_node_sync_test` |
| Reconnect after restart (no code) | Yes | Yes | PASS (host) | `two_node_sync_test` G |
| LAN sync phone ↔ phone | Yes | Two nodes, loopback | PASS (host) / phones BLOCKED | `two_node_sync_test` |
| LAN sync phone ↔ desktop | Yes | Yes | PASS (host) | `cross_platform_lan_sync_test` |
| Chunked sync (650 events) | Yes | Yes | PASS (host) | `two_node_sync_test` |
| Automatic retry / backoff | Yes | Yes | PASS (host) | `discovery_regression_test`, `two_node_sync_test` |
| BLE discovery (advertise/scan/GATT read) | Yes | Channel contract | BLOCKED | `hardware_services_test` |
| BLE clinical data transport | No | — | NOT IMPLEMENTED | `remaining-bugs.md` PS-015 |
| UDP LAN discovery | Yes | Code | BLOCKED (multicast on Android) | — |
| DORMANT mode (all radios off) | Yes | Yes | PASS (host) | `discovery_regression_test` |
| Foreground service | Yes | Build | BUILD | `MeshForegroundService.kt` |
| SQLite migration v1→v2, FK, WAL | Yes | Yes | PASS (host) | `database_regression_test` |
| Offline persistence across restart | Yes | Yes | PASS (host) | `database_regression_test`, `two_node_sync_test` G |
| Wi-Fi Direct | No | — | NOT IMPLEMENTED | removed fake service |
| Nostr relay bridge (Android) | No | — | NOT IMPLEMENTED | TS library only |
| Debug APK | Yes | Yes | PASS | `android-build-results.md` |
