# KV4P-HT iOS App

**Source:** `ios-src/KV4P HT/`
**Goal:** Native SwiftUI client for the KV4P-HT over BLE — voice RX/TX, APRS, memories — replacing the need for the Android/USB path on iPhone.
**Status:** Core voice path working. Background audio + PTT-only mic indicator implemented 2026-06-09; both need on-device verification. Full APRS (RX parse + message TX/ack + position beacon + map pins + settings) implemented 2026-06-09; needs on-air verification.

The app needs **official kv4p HT firmware 19 or newer** (release 2.1.0.1, see
https://github.com/VanceVagell/kv4p-ht). It disconnects from anything older and
says how to update (`MIN_FIRMWARE_VERSION`). This repo's `microcontroller-src/`
may lag behind; check upstream for protocol ground truth.

Release tag v2.1.0.1 and later upstream `main` **both report 19** but tune
differently, so the app must handle both; see "Radio state sync".

---

## Architecture

| File | Role |
|------|------|
| `BLEManager.swift` | `CBCentralManager` + `CBPeripheralDelegate` on a dedicated `bleQueue`. Scans/connects, KISS framing in/out, owns the `AudioManager`. |
| `AudioManager.swift` | Swift `actor`. AVAudioEngine playback via `AVAudioSourceNode` fed from a lock-free SPSC ring buffer; inline IMA ADPCM decode (RX) and encode (TX mic tap). |
| `KissProtocol.swift` | KISS framing + KV4P vendor frame build/parse. Also builds raw KISS DATA frames (cmd 0x00) carrying AX.25 bytes for APRS. |
| `RadioStore.swift` | `@Observable` app state: frequency, squelch, PTT, memories, APRS settings, scene-phase hooks. |
| `AX25.swift` | AX.25 UI-frame codec: callsign encode/decode, frame encode/decode (no FCS — firmware appends it). |
| `APRS.swift` | APRS payload parse/build by DTI: position (compressed + uncompressed), message/ack, object, weather. |
| `APRSController.swift` | `@Observable` APRS state: `APRSEntry` model, persistence (UserDefaults JSON), RX dedupe, auto-ack, message TX, position beacon (optionally on its own frequency). |
| `ContentView.swift` / `VoiceView` / `APRSView` / `MapView` / `MemoriesView` / `MoreView` | SwiftUI UI, custom tab bar. |
| `SpeechManager.swift` | Live-caption speech recognition fed from decoded RX samples. |
| `LocationManager.swift` | CoreLocation + MapKit reverse geocoding (locality for memory groups). |

### Protocol facts (firmware 19)

- BLE GATT: custom service `00000001-ba2a-46c9-ae49-01b0961f68bb`, TX char `...0003` (notify, radio→phone), RX char `...0002` (write-without-response, phone→radio).
- KISS framing over GATT; vendor frames carry 4-byte prefix + protocol version + command byte.
- Audio command **0x0C** both directions (FreeDV 2400B: **0x0E**). DesiredState is **0x0D**.
- Audio codec: **IMA ADPCM (WAV layout), 249 samples / 128 bytes per frame, 16 kHz wire rate** (firmware hardware stays 48 kHz internally).
- ESP32 streams RX audio only after a DesiredState with `RX_AUDIO_OPEN`.
- HELLO ends with a length-prefixed device name (`kv4p-vhf-XXXXXX`).
- **0x11** is a saved crash report, sent after every HELLO until the radio is
  power-cycled. Shown in More → Device & Firmware.
- Any KISS traffic over USB turns the radio's BLE off until a power cycle.

### Radio state sync

`RadioModuleController` compares each status frame with the last DesiredState
it sent. The channel shown, and the one PTT and packets use, is always the
*desired* one.

| Status frame | Meaning | App does |
|---|---|---|
| sequence behind, no error | tuning (v2.1.0.1 never reports this) | waits; resends after 2 s in case the frame was lost |
| sequence behind, error | module refused the channel; firmware doesn't retry | resends 3 times, then restores the last good channel and says so |
| sequence equal or ahead, content differs | the radio changed something itself | follows the radio; never re-requests PTT |
| sequence equal, error | a packet's own channel failed | sends a fresh sequence to clear it |

- PTT only sets the PTT flag. It never resends the channel.
- ON AIR shows once the radio reports TX for that PTT; before that, WAIT.
- Firmware unkeys by itself after about 1.6 s without audio, and at 200 s.
- Squelch and bandwidth changes wait for unkey: they retune the module, which
  drops the carrier.
- v2.1.0.1 retries a refused channel forever, so out-of-range tunes are never sent.
- If HELLO says the radio module wasn't found, no DesiredState or packet is sent.

`FirmwareSyncTests.swift` runs the controller against a fake of both builds.

### RX audio path

BLE notify → KISS parse → `feedAdpcmFrame` (decode + soft-clip) → ring buffer →
`AVAudioSourceNode` render callback. Jitter handling is a hysteresis gate in the
render thread: silence until 400 ms buffered (`startThreshold`), re-arm if it
drains below 100 ms. Sized for A2DP/BLE radio contention when AirPods are
connected (delivery gaps can reach ~1 s).

### TX audio path (PTT)

`inputNode` tap → linear resample to 16 kHz → accumulate 249-sample frames →
ADPCM encode → up to 3 blocks per vendor frame 0x0C, as the link's write size
allows (`TxAudioBatcher`) → GATT write. Tap is installed only while PTT
is held (see mic indicator section).

### FreeDV 2400B digital voice

The firmware runs the FreeDV 2400B modem. The app only exchanges **Codec2 1300**
frames with it: 320 samples at 8 kHz ↔ 7 bytes, one frame every 40 ms, one frame per
vendor command **0x0E** (both directions). This matches Android's implementation.

- **Enable:** set DesiredState flag `HOST_STATE_FREEDV_2400B` (bit 13). Only
  available when HELLO `features & 0x08`.
  - It's a channel property, like bandwidth. Set it in Settings → Radio →
    "Voice mode", or per memory (`Memory.freeDv2400b`, applied by
    `applyMemory`, so scan switches mode per channel too). Both are hidden
    unless the radio supports it.
  - Firmware doesn't persist the flag, so the app stores the current mode
    and re-pushes it on every connect.
- **In 2400B mode, firmware:**
  - ignores 0x0C TX audio and stops sending 0x0C RX audio
  - squelches on decoded frames
  - reports an SNR-derived value in the RSSI field
- **TX:** 16 kHz mic samples → 2:1 pair-average → `Codec2TxFramer` → 0x0E.
  - Frames must keep flowing while PTT is held (firmware TX watchdog is about 1.6 s).
  - A partial frame is dropped on PTT release.
- **RX:** 0x0E → `Codec2RxDecoder` (×2 sample duplication to 16 kHz) → same
  ring buffer / jitter gate as ADPCM.
- **Codec:** Codec2 1.2.0 (LGPL-2.1), vendored as the local Swift package
  [`ios-src/Codec2`](../ios-src/Codec2).
  Its notice, the LGPL text, and the bundled Kiss FFT (BSD) notice are shown
  in-app under About › Codec2 (`LICENSE-LGPL-2.1.txt`, `LICENSE-KissFFT.txt`).

---

## Background Audio (implemented 2026-06-09)

**Problem:** audio stopped when the app was backgrounded or the screen locked —
no `UIBackgroundModes`, no session/engine background hardening.

**Scope decision:** backgrounded-only. CBCentralManager *state restoration*
(system-kill recovery) deliberately deferred — the window is small once the
session stays active while connected.

### What was done

1. **`UIBackgroundModes` = `audio`, `bluetooth-central`.** Array keys have no
   `INFOPLIST_KEY_*` build setting, so a partial `Info.plist` is merged with the
   generated one (`GENERATE_INFOPLIST_FILE = YES` + `INFOPLIST_FILE`). A
   `PBXFileSystemSynchronizedBuildFileExceptionSet` in the pbxproj excludes the
   plist from Copy Bundle Resources — without it the build fails with
   "Multiple commands produce Info.plist" (Xcode synced folders auto-include
   every file).
2. **Engine restart retry** — `startEngineWithRetry()`: `setActive(true)` +
   `engine.start()` with 0.25/0.5/1 s backoff. Background restarts can fail
   transiently with `'!pla'` while another app holds the hardware.
3. **Interruption handling** — `.began` clears the buffer and re-arms the gate;
   `.ended` resumes even without `.shouldResume` (backgrounded resumes often
   omit it), with a 0.5 s grace delay. Failure sets `needsRestart`, recovered by
   `recoverIfNeeded()` on next foreground.
4. **Media-services reset** — observer rebuilds session *and* engine (old engine
   references dead AU instances after a server crash).
5. **BLE auto-reconnect** — on unexpected disconnect, `central.connect()` is
   re-issued for the same peripheral. Pending connects never time out; with
   `bluetooth-central` the system wakes the app when the radio reappears.
   `userInitiatedDisconnect` flag suppresses this for manual disconnects.
   Disconnect sequencing: `audio.stop()` completes before any reconnect's
   `audio.start()` (serialized through the actor).
6. **scenePhase** (`ContentView` → `RadioStore.enterBackground/enterForeground`)
   pauses UI-only work in background: waveform sample hook and live captions.
   The audio path itself is deliberately untouched by backgrounding.

Contract: **session active ⇔ radio connected.** `stop()` deactivates the
session so iOS can suspend the app when the radio is gone (battery).

---

## Mic Indicator Only During PTT (implemented 2026-06-09)

**Problem:** orange mic indicator showed the entire time the radio was
connected. Cause: session category `.playAndRecord` plus an `engine.inputNode`
poke at session start — mic hardware allocated for the whole session. iOS shows
the indicator whenever input IO is active, regardless of tap installation.

### Design: mode-switching session

| Mode | Category | Notes |
|------|----------|-------|
| RX (default) | `.playback` | No mic hardware, no indicator. Bluetooth output uses **A2DP** (better quality than HFP). |
| TX (PTT held) | `.playAndRecord` + `.defaultToSpeaker`, `.allowBluetoothHFP` | Mic tap installed; indicator on — correct, mic is in use. |

**Key constraint:** once `AVAudioEngine.inputNode` is accessed, the engine's AU
graph permanently enables input IO and can no longer start under `.playback`
(input format reads 0 Hz). So the TX→RX transition **rebuilds the engine** via
a factory (`makeEngine` / `rebuildEngine` in `AudioManager`). The
`AVAudioEngineConfigurationChange` observer is bound to the engine instance and
is re-registered after every rebuild.

- TX entry (`installMicTap`): stop engine → `.playAndRecord` → first
  `inputNode` access (mic allocates here) → install tap → start with retry.
  Failure falls back to RX mode cleanly (`fallBackToRxMode`).
- TX exit (`stopMicCapture`): remove tap → rebuild engine → `.playback` →
  re-register observers → start with retry.
- Media-services reset also rebuilds the engine.

`.playback` still satisfies the `audio` background mode; background PTT
(`.playAndRecord` activation while backgrounded) is also permitted under it.

---

## Memory Edit/Delete + Per-Memory Scan Toggle (implemented 2026-06-09)

`Memory` (`RadioStore.swift`) gained `scanEnabled: Bool = true`. A custom
`init(from decoder:)` decodes it via `decodeIfPresent(...) ?? true` so memories
saved before this field existed (UserDefaults JSON, key `savedMemories`) still
load correctly.

- **Edit/delete**: long-press a row in `MemoriesView` for a context menu
  (Edit / Delete). `AddMemoryView` now serves both add and edit — an optional
  `editing: Memory?` pre-fills fields and switches the title/save behavior.
  Edit preserves the memory's `id`/`notes`/`squelch`. `RadioStore.updateMemory`
  and `.deleteMemory` mutate `memories` (auto-persisted via existing `didSet`).
- **Scan toggle**: edit form has an "Include in Scan" row (`ListRow` +
  `KVToggle`, matching the Settings style). New `RadioStore.scanList` is
  `memories.filter(\.scanEnabled)`; scan tick/index logic and the Scan tab
  (`VoiceView` `ScanBody`) iterate `scanList` instead of `memories`.

Mirrors Android's `skipDuringScan` (inverted to a positive "include" toggle).

---

## RX Audio Soft Limiter Fix (implemented 2026-06-09)

`AudioManager.softClip` had a discontinuity at its 0.8 knee — output jumped
0.80 → 0.61 as input crossed it. With FM voice regularly peaking 0.7–1.0, this
modulated loud audio with audible crackle/distortion baked into the PCM before
the volume control (lowering volume didn't help). Fixed: identity below the
knee, tanh-compressed into `[0.8, 1.0)` above it, continuous in value and
slope at the knee.

---

## APRS (implemented 2026-06-09)

Full parity port of Android's APRS feature: RX parse, message TX with acks,
position beacon, map pins, settings. Deferred (matches Android's own deferred
extras): digipeat, MIC-E decode.

**Architecture:** the firmware is a full AFSK 1200-baud (Bell 202) modem — the
host does zero DSP. Host sends a raw AX.25 UI-frame (without FCS, firmware's
AfskModulator appends it) with the channel to send it on (vendor command 0x0F),
or as a KISS DATA frame (cmd 0x00) when the current channel is a repeater split.
Firmware self-keys PTT, modulates, transmits, un-keys, and returns to RX. RX direction: firmware demodulates and
sends decoded AX.25 bytes back as KISS DATA, which `BLEManager` now forwards
via `onAx25Frame` instead of dropping.

- **`AX25.swift`** — `AX25Callsign` (7-byte wire encode/decode: chars `<<1`,
  SSID byte `0x60 | (ssid<<1)`, last-address bit `0x01`, repeated bit `0x80`),
  `AX25Frame` (dest/src/digipeaters + payload, `encodedWithoutFCS()` /
  `init?(decoding:)`). Outgoing frames default dest to `APKVPA` (vendor
  TOCALL) and digipeaters to `[WIDE1-1, WIDE2-1]`.
- **`APRS.swift`** — `parseAPRSPayload` dispatches on the DTI (`!`/`=`/`/`/`@`
  position, `:` message/ack/rej, `;` object, `_`/`#`/`*` weather, else
  `.raw`). Builders `compressedPositionString` (base-91, mirrors
  `Position.toCompressedString`) and `messagePayload` (`:TO    :body{num`,
  67-char limit).
- **`APRSController.swift`** — `entries: [APRSEntry]` persisted to
  UserDefaults (`aprsEntries`, JSON, cap 500). RX dedupe by
  `source|dest|payload` key with 28 s TTL. Directed messages to my
  callsign-SSID get auto-acked; incoming `ackN`/`rejN` flip
  `wasAcknowledged` on the matching outgoing entry. `sendMessage(to:text:)`
  sanitizes `| ~ {`, defaults empty "to" to `BLN1CQ`, persists a wrapping
  message-number counter (max 99999). `sendPositionBeacon()` builds a
  compressed-position payload from `LocationManager`, with optional 0.01°
  rounding (`aprsPositionApprox`). A fixed beacon frequency travels with the
  packet, so the app never retunes for it. Beacon timer driven by `aprsBeaconEnabled` /
  `aprsBeaconIntervalMin`, paused during scan.
- **TX gating** — `RadioModuleController.ax25Route` decides where a packet may
  go. For 0x0F packets it is the only band check there is: firmware 19 sends
  them without looking at `TX_ALLOWED`. No PTT / mic involved.
- **Settings** (RadioStore, persisted UserDefaults `aprsSettings`):
  `aprsSymbol` (default `[`/table `/`), `aprsBeaconEnabled`,
  `aprsBeaconIntervalMin` (default 15), `aprsBeaconFrequency`
  (`Current`/`144.390`), `aprsPositionApprox`. `callsign` / `aprsSSID` feed
  `AX25Callsign`.
- **UI** — `APRSView` (list + filters + compose/reply sheets, ack
  badges), `MapView` (`APRSMapView` shows live station pins from latest
  position/object entry per callsign, tap → detail), `MoreView` →
  `BeaconSettingsView` (beacon toggle, interval, frequency, approx-position,
  symbol picker, "Beacon now").
- **Tests** — `APRSTests.swift`, 16 tests: AX.25 round-trip vs known frame
  bytes, callsign parse/encode, compressed/uncompressed position parse +
  round-trip (incl. pole/date-line extremes), message/ack parse, weather
  parse, message payload builder.

Needs on-air verification at 144.390 MHz: RX decode + map pins, beacon visible
on aprs.fi via igate, message+ack round trip with a second station,
fixed-frequency beacon leaves the tuned channel alone, voice PTT unaffected.

---

## Concurrency / project gotchas

- The Xcode project uses **MainActor default isolation** (Swift 6.2 default for
  new projects). Any type used off the main actor must be explicitly
  `nonisolated` — e.g. `PCMRingBuffer` (lock-protected, called from the RT
  render thread and BLE queue). Symptom otherwise: a wall of
  "main actor-isolated X cannot be referenced from a nonisolated context"
  warnings that become errors in Swift 6 language mode.
- `@preconcurrency import CoreBluetooth` — CoreBluetooth types aren't Sendable.
- CBCentralManager methods are thread-safe; callbacks arrive on `bleQueue`.
  Don't hop through `@Sendable` dispatch closures just to call `connect()`.
- Deployment target is iOS 18.0 — use current APIs (`AVAudioApplication`
  record permission, `Map(position:)` + `Annotation`). Anything newer needs an
  `#available` gate: live captions (`SpeechAnalyzer`) are iOS 26 only and
  report `CaptionsStatus.needsNewerOS` on older systems.
  Build is warning-clean as of `4c4aacd`; keep it that way.

---

## On-device verification checklist (pending)

Background audio:

1. RX playing → lock screen / home → audio continues.
2. Squelch closed 10+ min backgrounded → open squelch from second radio → audio
   resumes without foregrounding (validates gated-silence no-suspend assumption).
3. Phone call while backgrounded → end call → audio resumes (retry logs).
4. AirPods connect/disconnect while locked → engine restarts, audio resumes
   after ~400 ms gate fill.
5. PTT, lock screen mid-TX → TX frames keep flowing (`TX audio #` logs).
6. Radio power-cycle while backgrounded → session deactivates, app wakes on
   radio return, reconnects, audio resumes.
7. Xcode Energy gauge, 30 min backgrounded squelch-closed → near-idle CPU.

Mic indicator:

8. Plain RX (foreground + background): **no** orange dot.
9. PTT: dot on while held, off ~1 s after release; RX resumes after gate refill.
10. 5× rapid PTT cycles: no `-10868` / `'!pla'` errors.
11. Bluetooth audio: RX via A2DP, switches to HFP during PTT, returns after.
12. Locality string (MapKit reverse geocode) still reads "City, ST".

## Deferred / future

- CBCentralManager state restoration (`CBCentralManagerOptionRestoreIdentifierKey`)
  for system-kill recovery.
- `.mixWithOthers` user toggle (would trade away `.shouldResume` semantics).
- APRS digipeat and MIC-E decode (matches Android's own deferred extras).
