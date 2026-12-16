# ChirpDrop 2.0 — Two-Computer Acoustic Test Guide

Use this procedure to verify offline **GGWave text** and **OFDM file** transfers between **Computer A** and **Computer B** using only built-in speakers and microphones.

---

## 1. Bundle & Hardware Preparation (Both Computers)

1. Copy the entire `build\windows\x64\runner\Release\` folder from Computer A to a folder on Computer B (for example `C:\ChirpDrop2\`).
   - Required files already bundled in `Release\`: `chirpdrop.exe`, `ggwave.dll`, `flutter_windows.dll`, `data\`, and MSVC runtime DLLs (`vcruntime140.dll`, `msvcp140.dll`, etc.).
2. Place Computer A and Computer B `30–80 cm` apart on a desk in a quiet room, facing their speakers/microphones toward each other cleanly.
3. On **both** computers (Windows Sound Settings):
   - Disable **Audio Enhancements**, **Noise Suppression / AI noise canceling**, and **Spatial Sound** on the built-in speaker and microphone array.
   - Ensure Windows Microphone Privacy permission (`Allow desktop apps to access your microphone`) is **ON**.
   - Set built-in speaker volume to **60–80%** (avoid 100% clipping or <30% quiet fade).
   - Set built-in microphone input level cleanly (around **80–100%** without boost clipping).
4. Launch `chirpdrop.exe` on **Computer A** and **Computer B**.
5. On **both** computers, click the **tune icon** (`Audio Devices (Mic / Speaker)`) and confirm:
   - Microphone permission badge says **Windows microphone permission granted**.
   - Both Speaker Output and Microphone Input show **`48k OK`** (select the physical laptop speaker and microphone array explicitly if headsets/docks/HDMI are attached).

---

## 2. Create Deterministic Small Test Files (32–64 bytes recommended)

Run in PowerShell on each computer to create distinct tiny test files and record their SHA-256 hashes:

**On Computer A:**
```powershell
[System.IO.File]::WriteAllText("$env:USERPROFILE\Desktop\from_a.txt", "ChirpDrop2 two-PC OFDM payload from Computer A -> B [64B_TEST]!")
Get-FileHash "$env:USERPROFILE\Desktop\from_a.txt" -Algorithm SHA256
```

**On Computer B:**
```powershell
[System.IO.File]::WriteAllText("$env:USERPROFILE\Desktop\from_b.txt", "ChirpDrop2 two-PC OFDM payload from Computer B -> A [64B_TEST]!")
Get-FileHash "$env:USERPROFILE\Desktop\from_b.txt" -Algorithm SHA256
```

---

## 3. Execute the Four Two-Computer Tests

> Keep **only one** acoustic mode listening/transmitting at a time on a computer (ChirpDrop enforces mutual exclusion between GGWave Text Listener and OFDM File Listener).

### Test 1 — GGWave Text: Computer A → Computer B
1. On **Computer B**: open any conversation → click **Listen** on the GGWave bar (status turns green: `Listening on ...`).
2. On **Computer A**: open the same conversation → type `Hello from A! 🚀 नमस्ते` → press **Send**.
3. Wait ~2–4 seconds for playback + decode.
4. **Verify on Computer B:** Exact text `Hello from A! 🚀 नमस्ते` appears as an incoming message bubble; click **Stop** on Computer B's GGWave listener.

### Test 2 — GGWave Text: Computer B → Computer A
1. On **Computer A**: click **Listen** on the GGWave bar.
2. On **Computer B**: type `Reply from B! 🎧 Café` → press **Send**.
3. **Verify on Computer A:** Exact text `Reply from B! 🎧 Café` appears in the chat thread; click **Stop** on Computer A's GGWave listener.

### Test 3 — Small File (OFDM): Computer A → Computer B
1. On **Computer B**: return to the **Home** overview (with **GGWave Listen stopped**) → click **Start Listening** on the **Acoustic File Receiver** card.
2. On **Computer A**: inside a chat thread, click the **paperclip (`+`) button** → click **OFDM File** → pick `from_a.txt`.
3. Observe Computer A transmit `META` followed by ordered `CHUNK` frames, and Computer B decode chunks live and run SHA-256 verification.
4. **Verify on Computer B:** Receiver status shows **Verified SHA-256 & saved** under `%USERPROFILE%\Downloads\ChirpDrop\from_a.txt`. Compare hash:
   ```powershell
   Get-FileHash "$env:USERPROFILE\Downloads\ChirpDrop\from_a.txt" -Algorithm SHA256
   fc.exe /B "$env:USERPROFILE\Downloads\ChirpDrop\from_a.txt" "<path_to_copy_of_from_a.txt>"
   ```

### Test 4 — Small File (OFDM): Computer B → Computer A
1. On **Computer A**: return to **Home** (with **GGWave Listen stopped**) → click **Start Listening** on **Acoustic File Receiver**.
2. On **Computer B**: open a chat thread → paperclip → **OFDM File** → pick `from_b.txt`.
3. **Verify on Computer A:** Receiver status shows **Verified SHA-256 & saved** under `%USERPROFILE%\Downloads\ChirpDrop\from_b.txt`. Confirm exact SHA-256 match against Computer B's hash.
