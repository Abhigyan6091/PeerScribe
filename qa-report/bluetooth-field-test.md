# Bluetooth & two-phone field test — v1.2.0

**Status: BLOCKED.** No physical Android device was attached in this environment (`adb devices` returned nothing), and there is no emulator image. Every row below is **NOT TESTED** until it is run on real hardware. No result has been inferred or simulated.

## What BLE does in v1.2.0

- **Advertise:** service UUID `0x5053`, connectable, `ADVERTISE_MODE_BALANCED`.
- **GATT characteristic** `0x5054` (read) serves the beacon `{"v":2,"id":<node id>,"p":<port>,"ip":<LAN IP>}`. There are no secrets in it.
- **Scan:** filtered on `0x5053`, at most one GATT read per device every 15 s, connection with `TRANSPORT_LE`.
- **On a sighting:**
  - An **authorized** peer has its address updated and is synced over LAN.
  - An **unknown** device is only listed under *Nearby (not paired)*.
- **No clinical data over BLE** (PS-015). Both phones must share a Wi-Fi network or hotspot.

## Equipment

- Two Android phones, ideally one on Android 12–14 and one on Android ≤ 11.
- USB cables, and `adb` on the PC.
- A Wi-Fi hotspot: phone A can host it, or a separate router.
- Install the app from `build/app/outputs/flutter-apk/app-debug.apk`:

```powershell
adb -s <serialA> install -r app-debug.apk
```
```powershell
adb -s <serialB> install -r app-debug.apk
```

Capture logs on both phones for every run:

```powershell
adb -s <serialA> logcat -s PeerScribeNative flutter > fieldA.log
```

## Procedure and result sheet

| # | Step | Expected | A result | B result | Evidence |
|---|---|---|---|---|---|
| 1 | Install and launch on both | Home screen, no crash | NOT TESTED | NOT TESTED | screenshot |
| 2 | Settings → About fingerprint on each | Fingerprints differ (unique identity) | NOT TESTED | NOT TESTED | screenshot |
| 3 | Devices & Sync → ENABLE BLUETOOTH DISCOVERY; deny | "permission needed" shown; app keeps working | NOT TESTED | NOT TESTED | screenshot |
| 4 | Repeat and allow | "Bluetooth discovery: scanning" | NOT TESTED | NOT TESTED | screenshot + logcat |
| 5 | Turn Bluetooth off, then on | Status shows "Bluetooth is off", then resumes scanning automatically | NOT TESTED | NOT TESTED | logcat `onAdapterStateChanged` |
| 6 | Both on the same hotspot, wait 30 s | Each shows the other under *Nearby (not paired)* with an IP | NOT TESTED | NOT TESTED | screenshot |
| 7 | Read A's beacon with a BLE scanner app (e.g. nRF Connect) | Payload contains only v/id/p/ip, **no code** | NOT TESTED | — | screenshot |
| 8 | B: GENERATE PAIRING CODE. A: PAIR, enter wrong code 3× | 401 ×3, then "Too many failed attempts" | NOT TESTED | NOT TESTED | screenshot |
| 9 | B: new code; A: pair with correct code | Both show the **same** 6-char verification code | NOT TESTED | NOT TESTED | screenshots of both |
| 10 | A and B each create a casualty, triage and vitals, **offline** (airplane mode + Wi-Fi off) | Saved locally; "Waiting to sync" > 0 | NOT TESTED | NOT TESTED | screenshot |
| 11 | Reconnect Wi-Fi/hotspot only | Within ~1 min both phones show both casualties (automatic retry) | NOT TESTED | NOT TESTED | screenshots + logcat |
| 12 | SYNC NOW again | 0 received; no duplicate casualties | NOT TESTED | NOT TESTED | screenshot |
| 13 | Disconnect; A triages casualty X GREEN, B triages X RED; reconnect | Both show X as CONFLICT (GREEN vs RED) with RESOLVE | NOT TESTED | NOT TESTED | screenshots |
| 14 | Resolve on A (medical responder, note) | Both show resolved category after sync | NOT TESTED | NOT TESTED | screenshots |
| 15 | Walk out of Wi-Fi range during SYNC NOW | Sync fails cleanly; outbox kept; delivered after return | NOT TESTED | NOT TESTED | logcat |
| 16 | Lock screen 10 min in FIELD mode, add an event on the other phone | Notification "PeerScribe sync active"; event arrives | NOT TESTED | NOT TESTED | screenshot |
| 17 | Force-stop and reopen both; reboot one | Records persist; paired devices reconnect without a code | NOT TESTED | NOT TESTED | screenshot |
| 18 | B: REVOKE A. A: add event + SYNC NOW | A gets "Peer rejected sync"; B does not receive the event | NOT TESTED | NOT TESTED | screenshot |
| 19 | DORMANT on A | B no longer discovers A; A's notification disappears | NOT TESTED | NOT TESTED | screenshot |
| 20 | Photo (camera), dictation (mic), Record location | Real image / recognized text / real fix; denial shows a message and nothing is saved | NOT TESTED | NOT TESTED | screenshots |
| 21 | Run `flutter test integration_test/app_flow_test.dart -d <serial>` | Passes | NOT TESTED | NOT TESTED | console log |
| 22 | Battery: 1 h FIELD mode, screen off | Record % drop (`adb shell dumpsys batterystats`) | NOT TESTED | NOT TESTED | dumpsys |

Store evidence in `qa-report/evidence/screenshots/` and `qa-report/evidence/logs/field/`, then update this table.
