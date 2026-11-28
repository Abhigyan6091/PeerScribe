# Two-phone field test — v1.2.1 (automatic connection, Bluetooth data link)

## What changed after the first field report (2026-11-28)

| Field report | Root cause | Fix in 1.2.1 |
|---|---|---|
| "Could not reach the device" at `10.50.37.137:4322` | The app advertised the phone's **mobile-data (carrier) address**, which nearby phones can never reach | Only Wi-Fi/hotspot/Ethernet interfaces are advertised (`isLocalNetworkInterface`). With no Wi-Fi, no address is advertised and Bluetooth is used |
| Pairing code required; the shared code "didn't work" | The code was correct; the address was unreachable. Codes were also unwanted | No codes. Phones connect automatically by proving their device keys (pinned on first contact). Auto-connect switch (default on), plus Block/Unblock per device |
| Nothing synced over Bluetooth | Bluetooth only discovered devices | New BLE GATT data link: request characteristic `0x5055` (write) and response `0x5056` (notify), framed and paged. Wi-Fi is used when both phones are on the same network; otherwise Bluetooth |
| Red screen `_dependents.isEmpty` | A dialog's text controller was disposed while the dialog was still closing | Dialogs own and dispose their controllers (`TextPromptDialog`) |

**Host-verified:** sync over the Bluetooth link code path, with a simulated radio (`test/regression/ble_link_test.dart`), and automatic first-contact sync over Wi-Fi (`discovery_regression_test.dart`).

**Not yet verified:** the real Android radio (`BleLinkBridge.kt`). That's what this test is for.

## Setup

1. Install the new `app-debug.apk` on **both** phones. Uninstalling the old version first is fine: it gives each phone a fresh identity.
2. On both phones:
   - Turn Bluetooth on, and Location on (some phones need it for Bluetooth scanning).
   - Open PeerScribe and make sure the mode is **FIELD**.
   - Go to **DEVICES & SYNC**, tap **ENABLE BLUETOOTH** if shown, and allow *Nearby devices* and notifications.
   - Check that "Auto-connect to nearby PeerScribe phones" is **on**.
3. Keep the phones within about 5 m of each other, with PeerScribe open on both.

## Tests

| # | Network on the phones | Steps | Expected |
|---|---|---|---|
| 1 | **Mobile data ON, Wi-Fi OFF** (this failed before) | Create casualty X on A, wait ≤ 1 min | X appears on B. A's sync log shows a **Bluetooth** icon and "1 sent". "THIS PHONE" shows "No Wi-Fi/hotspot address — Bluetooth will be used" |
| 2 | Same | Create casualty Y on B | Y appears on A |
| 3 | Both on the **same Wi-Fi router** | Create casualty Z on A | Z appears on B; the sync log shows **Wi-Fi**. If the router isolates clients, Bluetooth is used instead (still syncs) |
| 4 | A's **hotspot**, B connected to it | Add vitals on B | Appear on A via Wi-Fi |
| 5 | **Airplane mode with Bluetooth on**, both phones | Add a note on A | Appears on B via Bluetooth |
| 6 | Any | On A, add a 2nd record while B is >20 m away, then walk back | Syncs automatically once in range (retry with backoff ≤ 5 min; pull down to refresh to retry now) |
| 7 | Any | Repeat SYNC NOW | "0 received"; no duplicate casualties |
| 8 | Any | Triage X GREEN on A and RED on B **while apart**, then bring them together | Both show X as CONFLICT (GREEN vs RED) with RESOLVE |
| 9 | Any | On B, tap BLOCK on A; add a record on A | It never reaches B; A's log shows "blocked". UNBLOCK restores sync |
| 10 | Any | Turn auto-connect OFF on B, install on a 3rd phone C | C cannot connect to B until B taps **ALLOW & CONNECT** |
| 11 | Any | Force-stop and reopen both phones | Records persist; phones reconnect by themselves |
| 12 | Any | Switch A to DORMANT | B no longer sees A; A's notification disappears |
| 13 | Any | Take a photo on A | Photo appears on B (over Bluetooth this can take 30–60 s) |

## If something fails, send

- A screenshot of **DEVICES & SYNC** on both phones (the THIS PHONE card, the device list, the SYNC LOG and the Bluetooth link counters at the bottom).
- If possible, the USB log:

```powershell
adb logcat -s PeerScribeNative PeerScribeLink flutter
```

## Known limits

- **Speed:** Bluetooth carries roughly 10–50 KB/s, so photos are slow over it.
- **Range:** about 10 m indoors.
- **Visibility:** some phones stop Bluetooth advertising when the screen is off, despite the foreground service. If sync only works with the screen on, report the phone model.
- **Security trade-off of auto-connect:** any phone running PeerScribe nearby receives the casualty records. Records stay signed and encrypted in transit, and you can block devices or turn auto-connect off.
