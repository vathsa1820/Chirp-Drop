# ChirpDrop 2.0

Offline acoustic file and text transfer application using experimental QPSK/BPSK/16-QAM OFDM (files) and GGWave FSK (short UTF-8 text).

---

## Staging Encryption Architecture & Audit Notes

Incomplete and resumable file transfers (`manifest.json`, `payload.part`, `chunks.log`) are authenticated and encrypted at rest using ChaCha20-Poly1305 (`lib/services/transfer/staging_crypto.dart`) backed by per-transfer 256-bit random master keys stored via `SecureKeyStorage`:
- **Windows:** `WindowsDpapiKeyStorage` (`crypt32.dll` `CryptProtectData` / `CryptUnprotectData` per user).
- **Android:** `AndroidSecureStoragePlugin` (`AndroidKeyStore` AES-256-GCM master wrapping key + private `SharedPreferences`).

### Security Properties Verified in Code Audit
- **Key & domain separation:** HKDF-SHA256 derives distinct context root keys for payload chunk slots, `chunks.log` entries, and `manifest.json` envelopes (`ChirpDrop-v2-StagePayloadRoot`, `ChirpDrop-v2-StageLogRoot`, `ChirpDrop-StageManifestFileRoot-v1`), bound to `fileId`, `totalSize`, `chunkSize`, `chunkCount`, full `sha256Hex`, and hashed `fileName`.
- **Nonce uniqueness:** Each writer session draws fresh 16-byte CSPRNG salts (`_writerPayloadSalt`, `_writerLogSalt`, `_writerManifestSalt`) into HKDF-Extract and pairs the derived 256-bit session key with a strictly monotonic `uint48` counter in a 96-bit AEAD nonce. Per-call local nonce and AAD buffers avoid shared mutable scratch state.
- **Concurrent writer & crash protection:** `StagingWriterLock` enforces mutual exclusion (in-process registry + exclusive OS `.lock` file) against concurrent writers on `payload.part`, `chunks.log`, and legacy chunk files. Crash-time `loadForDiskResume` preserves both `payload.part` and leftover `payload.part.prev` during interrupted resumes, writes encrypted `chunks.log` lines immediately to OS buffers (flushed every 16 chunks), and rejects full-length or non-`ENC1:` tampered tail lines.
- **Directory binding & cleanup:** Manifest decryption validates inner vs. outer `fileId`/`sha256Prefix` and checkpoint folder identity. Completed, canceled, or integrity-failed transfers wipe memory caches, delete staging files/directories, and purge persisted staging keys (`WindowsDpapiKeyStorage` zeroes `.dpapi`/`.tmp` blobs before unlinking; `AndroidSecureStoragePlugin` commits removals synchronously).

### Remaining Review Requirements (Not Production-Certified)
- **Not externally audited:** No independent third-party cryptographic review or FIPS validation has been performed.
- **Dart runtime memory lifetime:** `Uint8List` zeroing runs deterministically on owned buffers, but Dart VM/GC copies (e.g., internal `SecretBox` / `List<int>` copies or UTF-8 decode buffers) cannot be guaranteed memory-wiped like locked C/Rust native memory.
- **Android backup & manifest hardening:** Review `android:allowBackup="false"` / `dataExtractionRules` before distributing on the Play Store so wrapped key preferences are excluded from cloud backups.
- **Unauthenticated crash-tail trade-off:** Very short partial `ENC1:` prefixes without a trailing newline in `chunks.log` are ignored to survive mid-write crashes; prior complete chunks remain protected by per-chunk SHA-256 + final full-file SHA-256.

---

## Android Release Signing & Build Packaging

Release signing credentials are **never** hardcoded or committed in version control (`/android/key.properties`, `*.jks`, `*.keystore`, `*.p12` are gitignored).

### Option A: Environment Variables (Recommended for CI)
```powershell
$env:CHIRPDROP_KEYSTORE_PATH = "E:\keys\chirpdrop-release.jks"
$env:CHIRPDROP_KEYSTORE_PASSWORD = "<store-password>"
$env:CHIRPDROP_KEY_ALIAS = "<key-alias>"
$env:CHIRPDROP_KEY_PASSWORD = "<key-password>"
```

### Option B: Untracked Local Properties File
1. Copy `android/key.properties.example` to `android/key.properties`.
2. Set `storeFile`, `storePassword`, `keyAlias`, and `keyPassword`.

### Build Commands (Keeping Caches on `E:` if C: Is Low on Space)
```powershell
$env:TEMP = "E:\flutter_temp"
$env:TMP = "E:\flutter_temp"
$env:GRADLE_USER_HOME = "E:\.gradle"
$env:JAVA_HOME = "E:\Android\Android Studio\jbr"
$env:ANDROID_HOME = "E:\Android\Sdk"
$env:ANDROID_SDK_ROOT = "E:\Android\Sdk"

flutter analyze
flutter test -j 2
flutter build apk --debug
flutter build apk --release
flutter build windows --release
```

Debug builds continue using the standard Android debug signing config. Without `CHIRPDROP_KEYSTORE_*` or `android/key.properties`, Gradle intentionally fails release packaging rather than silently signing a release APK with debug keys.

---

## Windows Release Packaging

After `flutter build windows --release`, run:
```powershell
.\tool\package_release.ps1
```
This validates `chirpdrop.exe`, `flutter_windows.dll`, `ggwave.dll`, bundled MSVC C++ runtime DLLs, and `data\` (`icudtl.dat`, `app.so`, `flutter_assets`), stages a self-contained folder + `INSTALL_AND_LAUNCH.txt`, creates `E:\ChirpDrop2_build\release_packages\ChirpDrop2-windows-x64.zip`, and inspects the Android release APK ABIs (`libggwave.so`, `libflutter.so`) and signing certificate.

**Distribution limitations:** The Windows bundle is an unsigned portable directory/ZIP archive; it does not include an MSIX/Inno installer or Authenticode code signature.

---

## Production Metadata, Safeguards & Privacy

- **Centralized Build Metadata (`lib/services/release/app_build_metadata.dart`):** Tracks `appName`, `packageId` (`com.example.chirpdrop`), semver (`CHIRPDROP_VERSION`, default `1.0.0`), `buildNumber` (`CHIRPDROP_BUILD_NUMBER`, default `1`), build mode, and release channel.
- **Release Validation (`lib/services/release/release_config_validator.dart` + Gradle checks):**
  - Rejects debug overrides, debug channels (`debug`/`dev`/`test`), and disabled at-rest staging encryption in release builds.
  - Verifies required native binaries/assets (`ggwave.dll`, `flutter_windows.dll`, `chirpdrop.exe`, `data/icudtl.dat`, `data/app.so` on Windows; `libggwave.so`, `RECORD_AUDIO`, and `isDebuggable == false` on Android).
  - `:app:verifyReleaseSigning` rejects debug or temporary verification keystores in release builds unless `CHIRPDROP_ALLOW_VERIFICATION_KEYSTORE=true` is set explicitly for isolated CI verification.
- **Privacy Disclosures & Sanitized Logging (`lib/services/release/privacy_disclosures.dart`, `safe_logger.dart`):**
  - Accessible via the Privacy icon in the Audio Devices dialog (`AudioDeviceDialog`), stating factually that microphone/speaker audio is used solely for local acoustic transfers, no internet/Wi-Fi/Bluetooth is used, files stay local, and pairing/encryption behavior carries no third-party certification claim.
  - `ChirpLogSanitizer` redacts `CDP2:` pairing bundles, `ENC1:`/`CDX2:` envelopes, private/session/master keys, and plaintext payload markers.

---

## Structured Transfer Diagnostics & Telemetry

- **Module:** `lib/services/diagnostics/transfer_diagnostics.dart` (`TransferDiagnosticsCollector`, `TransferDiagnosticsSession`, `TransferDiagnosticsExporter`), wired non-intrusively into `AcousticSendController` and `AcousticReceiveController` with zero protocol overhead and no stored file contents, keys, or pairing bundles.
- **Metrics Collected:** `transfer_id`, `direction`, `outcome`, `outcome_reason` / completion / cancellation / failure reason, timestamps, `duration_ms`, `total_bytes_transferred`, `expected_total_bytes`, `effective_throughput_bps`, `packets_sent`, `packets_received`, `packet_loss_count`, `packet_loss_rate`, `decode_failure_count`, `retransmission_count`, `crc_failure_count`, `selected_modulation`, `chunk_size`, `ack_window`, `transfer_mode`, `estimated_snr_db`, `evm_db`, `last_cfo_hz`, `avg_cfo_hz`, `is_encrypted`, and `app_version`.
- **Exports:** Both controllers expose `exportDiagnosticsJson()` and `exportDiagnosticsCsv()`; missing/unavailable PHY metrics serialize as JSON `null` and empty CSV fields cleanly.

