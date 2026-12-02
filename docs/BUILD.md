# Building PeerScribe

## Supported toolchain (v1.2.0)

| Component | Version | Why |
|---|---|---|
| Flutter | **3.44.6 stable** (Dart 3.12) | Pinned in CI (`.github/workflows/ci.yml`, `release.yml`). `CardThemeData` and the plugin set require ≥ 3.27; older pins (3.24) no longer compile. |
| JDK | 17 | Required by AGP 8.x |
| Android SDK | platform 36, build-tools 36 | `compileSdk`/`targetSdk` come from Flutter (36). `permission_handler` is held at 11.4 because its 13.x Android implementation requires platform 37. |
| Android Gradle Plugin | 8.11.1 | Flutter 3.44 requires ≥ 8.6 |
| Gradle | 8.14.3 | Required by AGP 8.11 |
| Kotlin | 2.2.20 | Flutter 3.44 warns below 2.2.20 |
| minSdk | 24 (Android 7.0) | |
| Node.js | ≥ 22.13 (22.x) or ≥ 23.4 | `--experimental-strip-types` + unflagged `node:sqlite` (`package.json` `engines`) |

## Android app

```powershell
cd apps/android-flutter
```
```powershell
flutter pub get
```
```powershell
flutter analyze
```
```powershell
flutter test
```
```powershell
flutter build apk --debug
```
Output: `build/app/outputs/flutter-apk/app-debug.apk` (debug-signed, for testing only).

### Release builds and signing

Release signing reads **only** `apps/android-flutter/android/key.properties` (git-ignored):

```
storeFile=C:\\path\\to\\peerscribe-release.jks
storePassword=...
keyAlias=peerscribe
keyPassword=...
```

Create a keystore once (keep it and its passwords out of the repository):

```powershell
keytool -genkeypair -v -keystore peerscribe-release.jks -alias peerscribe -keyalg RSA -keysize 4096 -validity 10000
```

Then:

```powershell
flutter build apk --release
```

Without `key.properties` the release build is **not** signed with the debug key (PS-031). Gradle produces `build/app/outputs/apk/release/app-release-unsigned.apk`, and Flutter copies it to `build/app/outputs/flutter-apk/app-release.apk`. Despite that name the APK has **no signature** (`apksigner verify` reports `DOES NOT VERIFY`), so Android will refuse to install it. It only proves that the release (AOT, R8) build compiles.

CI signs release builds only when the repository secrets `ANDROID_KEYSTORE_BASE64`, `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` and `ANDROID_KEY_PASSWORD` are set. The release workflow refuses to publish without them.

### On-device tests

```powershell
flutter devices
```
```powershell
flutter test integration_test/app_flow_test.dart -d <device-id>
```
This writes casualty records into the app's database on that device, so use a test device. For the two-phone procedure see `qa-report/bluetooth-field-test.md`.

## JavaScript packages / desktop

```powershell
npm ci
```
```powershell
npm test
```
```powershell
npm run test:protocol
```
```powershell
npm run test:electron
```
