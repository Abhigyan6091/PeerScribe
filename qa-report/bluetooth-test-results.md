# Bluetooth Test Results

## What the BLE implementation actually is

From `MainActivity.kt` and `ble_mesh_service.dart`:

1. **Advertise:** service UUID `0x5053`, connectable, no device name. Service data is used only when the payload is ≤ 24 bytes, but the real beacon JSON is always larger.
2. **GATT server:** one characteristic `0x5054` with READ and NOTIFY properties. It serves the beacon JSON `{id, r, g, p, ip, pin}`. There is **no write characteristic**, and NOTIFY is declared but never sent.
3. **Scan:** filter on `0x5053`, rate-limited to one event per MAC every 4 s. On each hit it connects over GATT, reads the beacon and disconnects.
4. **Dart:** it records the peer and, on first sighting, **calls LAN HTTP sync to the beacon's IP:port** (PS-002).

So BLE is **discovery only**. No patient, observation or vital data ever crosses Bluetooth. There is no BLE relay, multi-hop, chunking or mesh. The TypeScript `packages/platform-adapters` BLE code is a mock (`ble_mock.ts`), and the TS packet-framing/chunker is not used by Android.

## Test execution

No Android devices were attached, and the APK could not be built (PS-013), so **every on-air scenario is BLOCKED**. Rows marked "Logic" were exercised on the host against the real Dart code with a mocked platform channel.

| # | Scenario | Result | Evidence / note |
|---|---|---|---|
| 1 | Permission request | **FAIL (code)** | No runtime request exists anywhere (PS-014) |
| 2 | Permission denied | BLOCKED | Code: native returns `false`, Dart swallows it, UI shows "Listening…" forever |
| 3 | Permission granted | BLOCKED | Only possible via system Settings by hand |
| 4 | Bluetooth disabled | BLOCKED | Code returns `false` silently; no "enable Bluetooth" prompt |
| 5 | Bluetooth enabled | BLOCKED | — |
| 6 | Device discovery | BLOCKED (air); Logic PASS | A beacon injected on the channel is registered (P13/P16) |
| 7 | Nearby scanning | BLOCKED | — |
| 8 | Connection | BLOCKED | GATT connect is per-read and short-lived; `connectGatt` without `TRANSPORT_LE` |
| 9 | Disconnection | BLOCKED | — |
| 10 | Reconnection after loss | BLOCKED | Peer pruned after 60 s; auto-sync only on *first* sighting, so no reconnection sync |
| 11 | Send message | **NOT IMPLEMENTED (over BLE)** | No write path |
| 12 | Receive message | **NOT IMPLEMENTED (over BLE)** | — |
| 13 | Send patient update | NOT IMPLEMENTED (over BLE) | Sent over HTTP/LAN only |
| 14 | Receive patient update | NOT IMPLEMENTED (over BLE) | — |
| 15 | Clinical observations | NOT IMPLEMENTED (over BLE) | — |
| 16 | Vital signs sync | NOT IMPLEMENTED | No vitals at all (PS-017) |
| 17 | Duplicate prevention | N/A over BLE (LAN path: PASS at unit level) | `ingestBundle` duplicate check |
| 18 | Out-of-order delivery | N/A over BLE | — |
| 19 | Large payload | N/A over BLE; LAN path **FAIL (code)** | PS-018 |
| 20 | Interrupted transmission | BLOCKED | — |
| 21 | Out of range | BLOCKED | — |
| 22 | App to background | BLOCKED; **FAIL (code)** | No foreground service, so Android stops scanning and advertising in the background |
| 23 | Back to foreground | BLOCKED | `ensureServerRunning` re-inits discovery (but advertise/scan guards `_isAdvertising`/`_isScanning` stay `true`, so they are not restarted) |
| 24 | Adapter restart | BLOCKED; FAIL (code) | No adapter state receiver; flags stay `true`, so it never restarts |
| 25 | Battery optimisation | BLOCKED | No exemption request, no foreground service |
| — | Beacon confidentiality | **FAIL** | P12: PIN broadcast (PS-001) |
| — | Beacon trust | **FAIL** | P13/P16: rogue beacon gets data (PS-002) |
| — | Two phones discover each other | **FAIL (logic)** | Both advertise `id: node_mobile_flutter` and are keyed by that ID (PS-006) |

**Verdict:** BLE scanning and advertising code exists. **BLE synchronization does not exist.** Data exchange depends on both devices sharing an IP network (Wi-Fi or hotspot). Discovery is insecure in its current form.

## To run the on-air tests later

Two Android 12+ phones, the app built with Flutter 3.24.0 (as in CI), Bluetooth and location permissions granted manually in Settings, and both phones on the same hotspot. Then capture `adb logcat -s PeerScribeBLE` on both phones while opening the SYNC PEERS dialog.
