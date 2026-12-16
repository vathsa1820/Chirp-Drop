# ChirpDrop 2.0

**Offline encrypted messaging and file transfer over sound — no internet, Wi-Fi, or Bluetooth required.**

ChirpDrop 2.0 turns nearby speakers and microphones into an offline local communication link. One device plays encoded audio tones through its speaker, and a nearby device listens through its microphone to reconstruct messages and files while keeping everything private and verified.

---

## 1. Project Introduction

### What is ChirpDrop?
ChirpDrop 2.0 is a cross-platform Flutter application for **offline, device-to-device messaging and file sharing using sound waves** (`48,000 Hz` mono audio).

### Why We Built It
Wireless radios (Wi-Fi, cellular data, and Bluetooth) are not always available or allowed — for example in offline labs, isolated networks, remote field environments, or emergency setups. ChirpDrop explores how far everyday built-in laptop speakers and phone microphones can go for trustworthy nearby communication without any network infrastructure.

### How Sound Transfers Data Without Internet, Wi-Fi, or Bluetooth
Actual ChirpDrop data transmission takes place through speakers and microphones. It does not require an internet connection, Wi-Fi or Bluetooth transport.
1. The sending app converts text or file bytes into encrypted, error-checked packets.
2. Those packets are modulated into audible sound waveforms (`1.2–3.5 kHz` for OFDM file data; GGWave tones for short text and pairing).
3. The receiving device captures the sound from the air using its microphone, demodulates the tones back into bytes, verifies integrity and authenticity, and saves or displays the result locally.

---

## 2. Features

We clearly separate features that work in the app today from features that are experimental, disabled by default, or prepared only in source code.

| Feature | Status | Details |
| :--- | :--- | :--- |
| **ChirpText (Acoustic Text)** | **Implemented & Tested** | Short UTF-8 text messaging via GGWave inside chat threads (**Listen / Stop** toggle). Supports up to `140` bytes unencrypted (Broadcast Room) or `71` bytes plaintext inside authenticated encrypted `CD2:` envelopes. |
| **Automatic Acoustic Pairing** | **Implemented & Tested** | Discovers nearby devices via `CDB1` sound beacons, taps **Connect** for an automatic X25519 + HKDF cryptographic handshake (`CDH1`), and requires matching **6-digit security confirmation (SAS)** on both screens before trusting. |
| **Trusted Devices & Reconnect** | **Implemented & Tested** | Stores verified peers in secure platform storage (`Windows DPAPI`, `AndroidKeyStore`). Supports automatic chat creation, **Reconnect** without repeating SAS, **Disconnect**, **Unpair**, and contact/chat deletion. |
| **Profile & Authenticated Sharing** | **Implemented & Tested** | Local display name, About text, profile photo, and unique ChirpDrop ID. Profile details can be sent over sound (`CDUP`) to verified peers only. |
| **Acoustic File Transfer (OFDM)** | **Implemented (Small Files Physically Verified)** | Sends photos (`JPG`, `JPEG`, `PNG`, `WEBP`, `GIF`) and files (`PDF`, `ZIP`, binary documents) byte-for-byte with `K=7 Rate-1/2` FEC, `CRC-32`, encryption at rest/in transit, Stop-and-Wait ARQ, resume after interruption, and final **SHA-256** verification. |
| **High-Throughput Policy (`16-QAM`, Selective-Repeat, 512/960 B chunks)** | **Experimental / Disabled by Default** | Implemented in the transfer engine and tested in automated suites, but disabled in default UI (`TransferPolicy.conservative` uses `QPSK`, `32–256 B` chunks, Stop-and-Wait `W=1`) for stability. |
| **macOS & iOS Support** | **Prepared in Source Only** | Native Swift audio, keychain, file picker, and GGWave export files exist in `ios/` and `macos/`, but have **not** been compiled or tested on Apple hardware yet. |
| **Video Transfer** | **Not Supported** | Video attachments are not supported by the attachment picker, chat preview, or current acoustic throughput. |

---

## 3. How It Works

ChirpDrop combines two complementary acoustic engines inside one application:

1. **GGWave (FSK Audio) — Control, Discovery & Short Text**
   - Used for lightweight signals: nearby discovery beacons (`CDB1`), automatic X25519 pairing handshakes (`CDH1`), short **ChirpText** chat messages, and verified profile updates (`CDUP`).
   - Plays compact multi-frequency tones via the bundled native C++ `ggwave` library (`ggwave.dll` on Windows, `libggwave.so` on Android).

2. **Custom OFDM Acoustic Modem — Encrypted File Transfer**
   - Built in pure Dart specifically for reliable binary data:
     - Packs file metadata (`META`) and file pieces (`CHUNK`) inside `CRC-32` frames and `ChaCha20-Poly1305` / `AES-256-GCM` authenticated encryption envelopes.
     - Protects bits against acoustic noise using `K=7 Rate-1/2` convolutional Forward Error Correction (FEC) and frequency interleaving across `80` data subcarriers (`1218.75–3445.31 Hz`) plus `16` pilot subcarriers.
     - Prepends a synchronization chirp and Long Training Field (LTF) so the receiver can lock onto timing, compensate clock frequency offset (CFO), and recover weak carriers.
     - Exchanges **ACKs** so missing or corrupted chunks are retransmitted and interrupted transfers can resume without resending already-verified chunks.
     - Confirms transfer completion **only** after full-file **SHA-256** verification matches on disk.

### Architecture Overview

```text
+--------------------------------------------------------------------------+
|                         Flutter UI Layer (lib/)                          |
|  Chats & Composer | Contacts & Devices | File Transfer | Profile | Trust |
+------------------------------------+-------------------------------------+
                                     |
                                     v
+--------------------------------------------------------------------------+
|                   Application Controllers & Security                     |
|  - AcousticDiscoveryService & AutomaticPairingCoordinator (X25519/SAS)   |
|  - AcousticTextController (ChirpText E2E / Broadcast)                    |
|  - AcousticSendController & AcousticReceiveController (ARQ & Resume)     |
|  - TransferResumeStore + ChirpCrypto (ChaCha20-Poly1305 / AES-256-GCM)   |
+---------------------+-------------------------------+--------------------+
                      |                               |
                      v                               v
+----------------------------------+  +------------------------------------+
|       GGWave Native FFI          |  |    Pure Dart Acoustic OFDM PHY     |
|  - Built from native/ggwave/     |  |  - Framing + CRC-32 + K=7 FEC      |
|  - Text, Beacons, Pairing, Profile| |  - 2048-FFT QPSK/BPSK/16-QAM       |
+---------------------+------------+  +---------------+--------------------+
                      |                               |
                      +---------------+---------------+
                                      |  48,000 Hz Mono Float32 PCM
                                      v
+--------------------------------------------------------------------------+
|                   Platform Audio & Secure Key Storage                    |
|  - Windows: WinMM FFI (winmm.dll) + Windows DPAPI (crypt32.dll)          |
|  - Android: AudioRecord / AudioTrack (Kotlin) + AndroidKeyStore          |
|  - Apple (uncompiled): AVAudioEngine Swift + Apple Keychain              |
+--------------------------------------------------------------------------+
                                      |
                                      v
                     Speaker  --->   Air   --->  Microphone
```

---

## 4. Requirements

### Software & Toolchain
Based on [pubspec.yaml](pubspec.yaml) and [android/app/build.gradle.kts](android/app/build.gradle.kts):
- **Dart SDK:** `^3.14.2`
- **Flutter SDK:** Tested on **Flutter `3.50.2`** (`stable` channel)
- **Windows builds:** Windows 10/11 (x64) with Visual Studio Desktop C++ workload & CMake
- **Android builds:** Android Studio / Android SDK, Android NDK, CMake, and **JDK 17**

### Hardware
- Two nearby devices (Windows laptops or Android phone + Windows laptop)
- Working **speaker** and **microphone** on each device supporting **`48,000 Hz` mono audio**

### Platform Support Matrix (Honest Status)

| Platform | Build Status | Testing Status |
| :--- | :--- | :--- |
| **Windows (x64)** | Compiles (`flutter build windows --release`) | **Verified:** Full automated test suite, physical hardware audio verification, physical GGWave text, small OFDM file transfer, and two-PC setup guide. |
| **Android (ARM64 / ARMv7)** | Compiles (`flutter build apk --debug`; release requires keystore) | **Partially Verified:** Native Kotlin audio + `libggwave.so` compile cleanly and unit tests pass; initial Windows ↔ Android pairing/text hardware tests ran during development, while full cross-device file transfer benchmarks remain ongoing. |
| **macOS & iOS** | Source adapters only | **Uncompiled & Untested:** Requires macOS + Xcode to compile and verify on real hardware. |

---

## 5. Installation and Setup

### Step 1: Clone the Repository
```bash
git clone https://github.com/vathsa1820/Chirp-Drop.git
cd Chirp-Drop
```

### Step 2: Install Dependencies
```bash
flutter pub get
```

### Step 3: Run on Windows
Make sure a microphone and speaker are enabled, then launch:
```bash
flutter run -d windows
```
To build a standalone Windows Release folder:
```bash
flutter build windows --release
```
The output executable and required DLLs (`chirpdrop.exe`, `flutter_windows.dll`, `ggwave.dll`, `data/`) will be generated under `build\windows\x64\runner\Release\`.

### Step 4: Run on Android
Connect an Android device with USB Debugging enabled (or start an emulator with audio support):
```bash
flutter run -d android
```
To build an Android Debug APK:
```bash
flutter build apk --debug
```
The debug APK is generated at `build\app\outputs\flutter-apk\app-debug.apk`.

> **Note on Android Release Builds:** Release builds intentionally fail unless valid release signing credentials are supplied via untracked `android/key.properties` (see [android/key.properties.example](android/key.properties.example)) or `CHIRPDROP_KEYSTORE_PATH`, `CHIRPDROP_KEYSTORE_PASSWORD`, `CHIRPDROP_KEY_ALIAS`, and `CHIRPDROP_KEY_PASSWORD` environment variables. Never commit `.jks`, `.keystore`, `.p12`, or `key.properties` files.

---

## 6. How to Use ChirpDrop

Place both devices **`30–80 cm` apart** in a quiet room, set speaker volume around **60–80%** (clear without distortion), and turn off OS noise suppression / "Audio Enhancements" if available.

1. **Open the app on both devices** and **grant Microphone permission** when prompted.
   - Optional: Click the **Audio Devices (tune icon)** to confirm both Microphone Input and Speaker Output show **`48k OK`** and point to the built-in laptop/phone speaker and mic (not a muted headset or HDMI monitor).
2. **Scan for nearby devices:**
   - Open **Contacts & Devices** on both devices.
   - Tap **Scan Nearby** on both devices, and tap **Announce Presence** on the peer you want to discover.
3. **Connect and verify the matching security code:**
   - When the nearby peer appears, tap **Connect** on one device.
   - Keep scanning active and wait **`~15–20 seconds`** while both devices exchange their acoustic `CDH1` handshake tones (Offer + Response).
4. **Confirm trust on both devices:**
   - Both screens will display **First-Time Trust Confirmation** with a **6-digit number**.
   - Check that the 6 digits are **identical** on both screens, then tap **Confirm Connection** on both devices.
   - An encrypted session opens automatically inside **Chats**.
5. **Send and receive text messages (`ChirpText`):**
   - Inside the chat thread, tap **Listen** on the **ChirpText** bar on the receiving device.
   - Type a short message on the sending device and press **Send**.
   - Wait `2–4` seconds for the message to decode and appear. Tap **Stop** when done listening so the microphone is freed for other modes.
6. **Reconnect to a previously trusted device:**
   - Open **Contacts & Devices**. Your previously paired peer appears under Trusted Devices.
   - Tap **Reconnect** (with discovery scanning enabled on the peer) to rotate keys and reopen your existing encrypted chat history without repeating the 6-digit confirmation.
7. **Update and share your profile:**
   - Open **Profile** from the navigation menu.
   - Tap **Edit Profile** to change your **Display Name**, **About** status, or profile photo, then save.
   - While connected to a trusted peer (who has ChirpText **Listen** active), tap **Share to \<Peer Name\>** to send your updated profile over sound.
8. **Send and receive a file (`Acoustic File Transfer`):**
   - ChirpDrop allows only **one** microphone listener at a time. Make sure **ChirpText Listen** and **Scan Nearby** are stopped on the receiving device.
   - On the **receiving device**, open **Acoustic File Transfer** and tap **Start Listening**.
   - On the **sending device**, open your paired peer's chat, tap the attachment button (**paperclip / `+`**), and choose **Photos**, **Files**, or **Send File**.
   - Wait for `META` + `CHUNK` playback, ACKs, and final **SHA-256 verification**. Verified received files are saved locally in the app's Downloads/ChirpDrop receive folder.

---

## 7. How to Test

### 1. Static Analysis
```bash
flutter analyze
```

### 2. Automated Test Suite
Run all automated tests sequentially (recommended so audio/benchmark timing tests do not contend for CPU):
```bash
flutter test -j 1
```
Run a single test file (for example, automatic pairing):
```bash
flutter test -j 1 test/automatic_pairing_test.dart
```

### 3. Real Two-Device Acoustic Test
Follow the step-by-step physical checklist in [TWO_DEVICE_TEST_GUIDE.md](TWO_DEVICE_TEST_GUIDE.md), or use the hardware diagnostic scripts in `tool/`:
- `tool/verify_windows_audio_hardware.dart` — checks Windows 48 kHz capture/playback hardware
- `tool/verify_physical_ggwave_text.dart` — single-PC speaker-to-mic GGWave verification
- `tool/verify_physical_ofdm_transmission.dart` — single-PC speaker-to-mic OFDM verification
- `tool/verify_physical_file_transfer.dart` — offline/hardware physical file-transfer verification tools

### Automated Tests vs. Physical Acoustic Tests
- **Automated tests (`flutter test`):** Run fast in software using simulated audio channels, synthetic noise/multipath/CFO models, and FFI loopback. Passing all tests proves protocol logic, encryption, CRC-32, FEC, SHA-256 verification, and UI flows are sound, **not** that two real rooms/speakers work without testing real hardware.
- **Physical tests:** Use real speakers, microphones, room acoustics, hardware mixer latency, and background noise between actual physical devices. Always test changes on real hardware before relying on physical transfer results.

---

## 8. Known Limitations

- **Current file-transfer speed is very slow:** Observed physical Windows-to-Windows OFDM transfer using the current conservative settings (`QPSK`, initial `32`-byte chunks, Stop-and-Wait ACK, and acoustic silence guards) measured **`1,408` bytes in `180` seconds (`~7.82 bytes/second`)**.
- **High-speed goal not met:** The target of **`1 MB` in under `120` seconds (`>= 8.5 KB/s`) has NOT been achieved**, and is physically impossible under the current `2.25 kHz` (`80`-carrier) OFDM configuration.
- **Small files only physically validated:** Small-file physical transfer has been demonstrated between two Windows laptops, including successful reconstruction and content verification of a text file. Large-file performance has not yet been physically validated (larger multi-megabyte streaming and resume tests have run in automated simulations only).
- **Security disclaimer:** ChirpDrop implements encrypted communication and authenticated pairing, but its security has not yet undergone an independent professional security audit.
- **Microphone contention:** Only one listener (`Contacts Scan`, `ChirpText Listen`, or `File Receiver Start Listening`) can actively use the microphone at once.
- **Environmental sensitivity:** Room echo, fan/traffic noise, speaker clipping, OS noise cancellation ("Audio Enhancements"), and large distances degrade decoding.
- **Apple platforms untested:** `ios/` and `macos/` native code has not been compiled or tested on Mac or iPhone hardware.
- **No video transfer:** Video files are not supported.

---

## 9. Troubleshooting

| Problem | Likely Cause & Fix |
| :--- | :--- |
| **Microphone permission denied / unavailable** | Allow microphone access in Windows Privacy Settings (*Allow desktop apps to access your microphone*) or Android App Permissions, then reopen the **Audio Devices** dialog and check status. |
| **Devices do not discover each other** | Confirm **Scan Nearby** is on for the listener and **Announce Presence** was tapped on the speaker. Disable OS **Audio Enhancements** / **Noise Suppression** on both devices, move within `30–80 cm`, and set speaker volume to `60–80%`. |
| **Pairing times out or shows SAS on only one device** | Do not stop scanning while pairing is in progress, and keep quiet during the `~15–20 s` Offer + Response exchange. Make sure both devices are using `48k OK` built-in speaker/mic devices (not Bluetooth headsets). |
| **Wrong microphone or speaker used** | Click the **Audio Devices (tune icon)** button in ChirpDrop and explicitly select your laptop's built-in **Speaker** and **Microphone Array**, avoiding virtual mixers, docks, or muted devices. |
| **File transfer pauses or shows `Interrupted`** | Keep the app open (or reopen **Acoustic File Transfer**) — verified chunks are saved encrypted on disk. Reconnect and send the exact same file again so ChirpDrop resumes only missing chunks. Ensure the source file was not edited during transfer. |
| **`Mic busy` error when starting File Listen or Sending** | Stop **ChirpText Listen** and **Scan Nearby** before tapping **Start Listening** in **Acoustic File Transfer** or sending a file with ACK enabled. |

---

## 10. Future Improvements

- **Higher-speed wideband OFDM modem:** Expand beyond the current `1.2–3.5 kHz` (`80`-carrier) band across a wider usable speaker-mic frequency range, shorten cyclic prefix overhead, and aggregate larger multi-chunk frames.
- **Production pipelining & adaptive modulation:** Validate and safely enable `Selective-Repeat` multi-chunk bursts (`W=4`/`W=8`), larger chunks (`512–960 B`), and `16-QAM` / higher-order modes on clean hardware links.
- **Dedicated acoustic hardware testing:** Evaluate higher-linearity external microphones/speakers and ultrasonic/near-ultrasonic transducers.
- **macOS & iOS compilation and physical tests:** Build in Xcode on macOS and verify iPhone ↔ Windows and Mac ↔ Android interoperability.
- **One-to-many verified communication:** Explore authenticated multi-receiver acoustic broadcasts for classroom or team settings.

---

## 11. Project Structure

```text
ChirpDrop2/
├── lib/
│   ├── main.dart                     # App entry point & initialization
│   ├── models/                       # UI models for chats, contacts, navigation
│   ├── screens/                      # HomeScreen & ChatScreen workflows
│   ├── theme/                        # Dark theme styling & colors
│   ├── widgets/                      # UI components (Chat, Contacts, Transfer, Profile, Trust dialog)
│   └── services/
│       ├── modem/                    # Custom OFDM transmitter, receiver, sync, CFO, LTF, FEC, CRC-32
│       ├── transfer/                 # File chunking, ARQ sessions, streaming I/O, staging crypto, resume
│       ├── security/                 # X25519 pairing, HKDF, AEAD envelopes, DPAPI/KeyStore storage
│       ├── discovery/                # Acoustic beacon TX/RX & nearby device discovery
│       ├── ggwave/                   # GGWave Dart FFI bindings & ChirpText controller
│       ├── chat/                     # Persistent chat history store
│       ├── profile/                  # Local profile store & authenticated profile sharing
│       ├── diagnostics/              # Transfer telemetry & JSON/CSV export
│       ├── platform/                 # Cross-platform service interfaces & Apple adapters
│       ├── release/                  # Build metadata, release validation, safe log sanitizer
│       └── src/                      # Windows WinMM & Android native audio backends
├── native/ggwave/                    # Bundled upstream GGWave C++ source & CMakeLists.txt
├── android/                          # Android Kotlin plugins (AudioRecord/Track, KeyStore, Files) & Gradle
├── windows/                          # Windows C++ Flutter runner & CMake build configuration
├── ios/ & macos/                     # Prepared Apple Swift plugins & Xcode projects (uncompiled)
├── test/                             # Automated Dart/Flutter unit, protocol, security & widget tests
├── tool/                             # Hardware verification, benchmarking & release-packaging scripts
├── TWO_DEVICE_TEST_GUIDE.md          # Step-by-step physical two-computer acoustic testing guide
└── pubspec.yaml                      # Dart SDK constraint & package dependencies
```

---

## 12. Team Contribution

1. **Clone and set up locally:**
   ```bash
   git clone https://github.com/vathsa1820/Chirp-Drop.git
   cd Chirp-Drop
   flutter pub get
   ```
2. **Create a feature branch from `main`:**
   ```bash
   git checkout main
   git pull origin main
   git checkout -b feature/short-description
   ```
3. **Make changes and run checks before committing:**
   ```bash
   flutter analyze
   flutter test -j 1
   ```
4. **Review, commit, and push your branch:**
   ```bash
   git status
   git add <files-you-changed>
   git commit -m "Describe your change clearly"
   git push -u origin feature/short-description
   ```
5. **Open a Pull Request** on GitHub (`https://github.com/vathsa1820/Chirp-Drop`) targeting `main` and summarize what was tested (automated tests vs. physical hardware).

> **Team Hygiene Rules:** Never commit build outputs (`build/`, `dist/`), local recordings (`*.wav`), `.env` files, `android/key.properties`, keystores (`*.jks`, `*.keystore`, `*.p12`), or personal computer paths.
