# Android build results — v1.2.0

Host: Windows 11, Flutter 3.44.6 stable / Dart 3.12.2, JDK 17.0.13 (`JAVA_HOME`), Android SDK platform 36 / build-tools 36. Logs are in `evidence/logs/v1.2/`.

## Toolchain decision (PS-013)

The audit found local Flutter 3.44.6 but CI pinned to 3.24.0. Flutter 3.24.0 was installed side by side (`<home>\Downloads\flutter-3.24.0`) to evaluate staying on it, but the project was **moved forward** instead:
- `CardThemeData` and the current plugin versions need ≥ 3.27.
- 3.44.6 is the current stable release.
- CI and release workflows now pin `3.44.6`.

The 3.24.0 install is not used by anything and can be deleted.

| Item | Before | After |
|---|---|---|
| Android Gradle Plugin | 8.5.0 (rejected by Flutter: min 8.6.0) | 8.11.1 |
| Gradle wrapper | 8.7 | 8.14.3 |
| Kotlin Gradle Plugin | 2.0.0 | 2.2.20 |
| `theme.dart` | `CardTheme` (compile error) | `CardThemeData` |
| `permission_handler` | — | 11.4.0 (its Android implementation 12.1.0 compiles against SDK 34). 13.x requires SDK platform 37, which is not installed |
| Release signing | debug key | `key.properties` or CI secrets; otherwise unsigned |
| Tracked machine files | `local.properties`, `GeneratedPluginRegistrant.java` committed | untracked (both were already in `.gitignore`) |

## Results

| Build | Command | Result | Evidence |
|---|---|---|---|
| Analyzer | `flutter analyze` | **No issues found** | `flutter_analyze.log` |
| Debug APK | `flutter build apk --debug` | **√ Built** `app-debug.apk` (164 MB, all ABIs, JIT) | `flutter_build_apk_debug.log`, `apk_debug_sha256.txt` |
| Debug APK signature | `apksigner verify --print-certs` | Verifies; signer `CN=Android Debug` (expected for debug builds) | `apksigner_debug.txt` |
| Debug APK manifest | `aapt dump badging` | `org.peerscribe.mobile` versionName 1.2.0, versionCode 5, minSdk 24, targetSdk 36; BLUETOOTH/BLUETOOTH_ADMIN `maxSdkVersion=30`; FOREGROUND_SERVICE(_CONNECTED_DEVICE), POST_NOTIFICATIONS present | `apk_debug_badging.txt` |
| Release APK (no keystore) | `flutter build apk --release` | **√ Built** `app-release.apk` (52.9 MB, AOT + R8) | `flutter_build_apk_release.log`, `apk_release_sha256.txt` |
| Release APK signature | `apksigner verify --verbose` | `DOES NOT VERIFY — Missing META-INF/MANIFEST.MF`, i.e. **unsigned, not debug-signed** (PS-031 verified) | `apksigner_release.txt` |
| Signed release APK | — | **Not produced.** No release keystore exists in this environment, and creating one for the project is the maintainer's decision | — |
| Install / run on device | `adb install` | **BLOCKED** (no device) | — |

SHA-256:
- `app-debug.apk`: `4c73b4bfc3ab8240034d5ed6eda11d8d89dd59de941e0752cf52276d99797381`
- `app-release.apk` (unsigned): `f66a5a2940b3f9e6644b00cdf37e8adcbb9d4fbebd84fd2989960ed4095d9189`

The APKs are build outputs under `apps/android-flutter/build/` and are not committed.
