# Performance and Stability Results

**No on-device measurements were taken.** No phone was attached and the APK could not be built (PS-013). Startup time, navigation latency, memory, CPU, battery and background behaviour are all **NOT TESTED**. No numbers are reported because none were measured.

## Host-side timings (from test logs, Windows 11)

| Item | Value | Source |
|---|---|---|
| Flutter unit suite (53 tests) | ~13 s | `flutter_test.log` |
| Node full suite (104 tests) | see `duration_ms` in log | `npm_test.log` |
| End-to-end LAN pair + sync, 2 events, loopback | < 4 s including peer spawn | `sync_exfil_probes.log` |

These are test-runner timings, not app performance.

## Scalability risks found in code

| Risk | Impact | Ref |
|---|---|---|
| `getAllEvents()` is called on *every* create, triage, observation and ingest (used for sequence numbers and projection) | Each new event costs O(total events). The home refresh projects every patient | `home_screen.dart`, `sync_manager.dart` |
| `ingestBundle` loads all events once, then runs a projection per incoming event | O(n·m) on large syncs | `sync_manager.dart` |
| Entire outbox sent per sync; photos inline base64 | Hard failure past 500 events or 2 MB | PS-018 |
| Home list uses `shrinkWrap` `ListView` inside `SingleChildScrollView` | Builds every row; janky at hundreds of patients | `home_screen.dart` |
| BLE scan in `SCAN_MODE_LOW_LATENCY`, advertise in `LOW_LATENCY` / `TX_POWER_HIGH`, never stopped (even in DORMANT) | High battery drain | PS-026 |
| UDP announce every 5 s, forever | Battery / airtime | `mdns_discovery_service.dart` |
| No foreground service | OS will kill background sync | bluetooth-test-results |

## To measure later (on two phones)

```powershell
adb shell am start -W -n org.peerscribe.mobile/.MainActivity
```
```powershell
adb shell dumpsys meminfo org.peerscribe.mobile
```
```powershell
adb shell dumpsys batterystats --reset
```
Seed 1,000 / 5,000 events and time the home refresh and a full sync.
