# StrideGuard

ECE 590 running-gait monitoring prototype: a shoe-mounted IMU and XIAO ESP32-C3 send data over BLE to an Adafruit ESP32-S3 Feather wrist unit with a DRV2605L haptic driver. The intended system monitors sustained deviation from a runner's initial baseline and presents the same processed information on a mobile-friendly dashboard.

The V2 system (`Foot pod/`, `Wrist unit/`, and `StrideGuard App/`) implements the full end-to-end BLE pipeline: on-device 100 Hz stride/impact/roll detection, 20-byte binary BLE telemetry, differentiated 1/2/3-pulse wrist haptic alerts, and a native SwiftUI iOS dashboard with multi-scale real-time graphing and persistent on-device session storage.

## Current projects

| Directory | Purpose | Current status |
| --- | --- | --- |
| `Foot pod/` | Deployment V2 shoe-mounted foot firmware (`foot_gait_monitor.ino`, `GaitMonitor.h`, `GaitEventProtocol.h`, `WalkingConfig.h`) | Active; 100 Hz IMU acquisition, 20-stride baseline engine, cold-boot I2C retry for LiPo power, `+9 dBm` (`ESP_PWR_LVL_P9`) BLE TX power |
| `Wrist unit/` | Deployment V2 dual-role BLE wrist gateway and DRV2605L haptic controller (`wrist_gait_monitor.ino`, `GaitEventProtocol.h`) | Active; connects to foot pod, drives 1/2/3-pulse alerts, and forwards 20-byte V2 telemetry to the iOS app over BLE |
| `StrideGuard App/` | Native iOS app (`ContentView.swift`, `MyApp.swift`, `GaitV2Parser.swift`) built with SwiftUI, Charts, and CoreBluetooth | Active; live cadence/speed/roll telemetry, `30s`/`1m`/`5m`/`All` dynamic-Y charts, permanent calibration latch, JSON session persistence |
| `firmware/strideguard_v2/` | V2 firmware reference sources, Python PC walk logger (`pc_logger/record_walk.py`), and C++ host unit tests (`tests/run_tests.py`) | Reference & automated verification; see [V2 guide](firmware/strideguard_v2/README.md) and [phone test guide](firmware/strideguard_v2/PHONE_TEST.md) |
| `firmware/foot_hand_motion_test/` | Calibration gestures plus independent real 50 Hz motion samples over BLE | Protocol v2; Foot `c`/`m` controls sample streaming; current edits checked with host simulation |
| `firmware/wrist_hand_motion_test/` | 20-interval calibration, then fixed-threshold vigorous-motion detection | 500 ms RMS windows; four high windows latch an alarm until `s`; current edits checked with host simulation |
| `firmware/foot_full_ble_test/` | Foot IMU acquisition and BLE notification server | Original full hardware-test source preserved |
| `firmware/wrist_full_system_test/` | BLE receiver, wrist IMU, and manual vibration test | Original full hardware-test source preserved; no automatic gait detector integrated |
| `algorithm_demo/gait_stability_sim/` | Independent baseline-relative stride-timing simulation | Software detector tested on generated events; no real IMU input |
| `app/` | Web dashboard (React + TypeScript) | Demo sessions and USB processed-metric input; not yet connected to the firmware's raw output |

## Start here: full V2 shoe-mounted system and iOS app

### 1. Upload the V2 firmware
Keep every sketch independent with all accompanying headers in its own folder:

1. **Foot Pod (`Foot pod/foot_gait_monitor.ino`):**
   - Select **Seeed XIAO ESP32C3** (`D4`/`D5` I2C to `Adafruit_LSM6DS3TRC` at `0x6A`, 400 kHz).
   - Keep `GaitEventProtocol.h`, `GaitMonitor.h`, and `WalkingConfig.h` in `Foot pod/`.
   - Upload and disconnect USB to run on a 3.7 V LiPo battery. Cold-boot I2C retries and `ESP_PWR_LVL_P9` TX power are enabled for shoe-mounted battery operation.
   - When mounting in a 3D-printed shoe enclosure, mount on the top laces/instep with the XIAO ceramic antenna facing upward/outward and kept clear of the LiPo battery pouch.
2. **Wrist Unit (`Wrist unit/wrist_gait_monitor.ino`):**
   - Select **Adafruit Feather ESP32-S3 No PSRAM** with **Tools > USB CDC On Boot: Enabled**.
   - Keep `GaitEventProtocol.h` in `Wrist unit/` and connect the DRV2605L haptic driver on the board's default I2C pins.
   - Upload and verify at **115200 baud** (if connected over USB) that the wrist advertises `StrideGuard_Wrist_Gait_V2` (`Service: 87654321-4321-4321-4321-BA0987654321`, `Notify Char: FEDCBAFE-4321-4321-4321-FEDCBAFEDCBA`).

### 2. Build and run the iOS app (`StrideGuard App/`)
1. Open `StrideGuard App/StrideGuard App.xcodeproj` in Xcode on macOS and select a physical iPhone target.
2. Ensure Bluetooth access is enabled in iOS **Settings > StrideGuard**, and disconnect/close third-party BLE utilities (such as LightBlue or nRF Connect) so the wrist peripheral slot is free.
3. Build and run (`Cmd + R`). The app automatically scans for and subscribes to `StrideGuard_Wrist_Gait_V2`.

### 3. Calibration, monitoring, and alerts
1. Power on the foot pod and wrist unit, then stand still for **3 seconds** (`StartupSettleMs`) until both **Wrist Gateway** and **Foot Sensor (V2)** display **Streaming** in the app (a 12-second packet grace window prevents UI flickering during brief shoe-mounted RF drops).
2. Tap **Start Live Session** and walk steadily for **20 strides** (8 strides in handheld profile). The app displays real step-count progress (`CALIBRATING (x/20)`) and locks permanently to **CALIBRATED • WALKING** once the baseline is ready.
3. Stopping for >2.5 seconds transitions the badge to **CALIBRATED • STOPPED** while preserving the baseline and session metrics—calibration never resets unless the foot pod physically reboots or receives a reset command.
4. **Haptic & App Alerts:**
   - **1 Pulse:** Timing Deviation (sustained stride interval outlier)
   - **2 Pulses:** Hard Landing (peak impact acceleration above personalized threshold)
   - **3 Pulses:** Suspected Sudden Roll (when anatomical roll axis is confirmed)
5. **Live Graphing & Persistence:** Switch the live cadence chart between `30s`, `1m`, `5m`, and `All` with automatic dynamic Y-axis scaling. Tap **End** -> **Save Session** to persist sessions to `Documents/strideguard_sessions_v2.json` so History, 7-Day Step Volume, and Trends survive app force-closes.

### Serial / BLE control commands (`115200 baud`)
Send single-character commands over USB Serial to either the foot pod or wrist unit (forwarded over BLE): `w` (walking profile, 20 strides), `d` (handheld profile, 8 strides), `x`/`y`/`z` (confirm roll axis and reset baseline), `n` (disable roll detection and reset baseline), `r` (reset baseline), `p`/`g` (pause/resume monitoring), and `s` (request `Status`/`Baseline`).

### V2 host tests and PC logger
Run the V2 C++ host test suite or USB walk logger from the repository root:

```sh
python3 firmware/strideguard_v2/tests/run_tests.py
python3 firmware/strideguard_v2/pc_logger/record_walk.py
```

## Bench test: move the real foot module by hand

Use the [quick test checklist](firmware/QUICK_TEST.md) for the complete procedure from wrist reset through calibration, automatic alarm, acknowledgement, and recovery.

Follow the [two-window hand-motion guide](firmware/HAND_MOTION_TEST.md). Open `firmware/foot_hand_motion_test/foot_hand_motion_test.ino` in the foot window and `firmware/wrist_hand_motion_test/wrist_hand_motion_test.ino` in the wrist window. Upload both to their actual boards. Keep all accompanying headers in their respective sketch folders.

This test reads the real Foot IMU. Upload **both matching protocol-v2 sketches** with their headers. Send `c` to Foot to keep continuous sample transmission off, then send `r` to Wrist. Perform at least 21 evenly spaced tilt-and-hold gestures to collect 20 valid intervals, and wait for `BASELINE_READY`. Pauses retain calibration progress.

After calibration, send **`m` to Foot** to enable the continuous sample stream. **Continuous motion samples replace gesture timing as the alarm input**. Hold still or move gently for STABLE; move the module continuously and vigorously for about 3-4 seconds to test the alarm. No metronome, quiet hold, or new gesture events are needed in this stage. Each 500 ms window computes acceleration-deviation and gyro RMS. Four consecutive windows above the fixed demo limits enter UNSTABLE and latch continuous vibration; `s` stops vibration and keeps the baseline. The timing baseline is retained but does not set the fixed intensity thresholds. These are adjustable bench-demo limits, not validated gait criteria. See the [copy/paste update map](firmware/ARDUINO_UPDATE.md) and [full technical guide](firmware/HAND_MOTION_TEST.md).

## Optional synthetic-input algorithm simulation

Open `algorithm_demo/gait_stability_sim/gait_stability_sim.ino` in Arduino IDE. Keep `GaitStabilityDetector.h` in the same folder. Upload to the actual wrist board using the team's validated board/USB settings. No foot node, IMU, or motor is needed with the default settings.

Open Serial Monitor at **115200 baud**, wait about **22.5 seconds** for `BASELINE_READY`, then send `u` for sustained irregular timing, `n` for recovery, or `s` for a single disturbance. See the [algorithm guide](algorithm_demo/README.md) for parameters, commands, validation, and optional motor output.

This is a separate sketch. Uploading it replaces the wrist's running BLE firmware. To restore the hardware test, upload `Wrist unit/wrist_gait_monitor.ino` (for V2) or `firmware/wrist_full_system_test/wrist_full_system_test.ino` (for the original hardware test) again. Keep every sketch independent; never combine their `setup()` and `loop()` functions.

## Original hardware tests

Open each `.ino` from its own matching folder under `firmware/`. Select the actual board and port separately. The foot source assumes XIAO ESP32-C3 with D4/D5 for I2C. The wrist uses the selected board's default I2C pins. Both require an IMU at `0x6A`; the wrist also requires its DRV2605L before starting BLE.

Start the foot first, then reset the wrist. The wrist scans once for five seconds. Use **115200 baud** and send `v` to the wrist for the existing manual vibration test. These original sketches stream raw six-axis readings with no gait-event extraction or automatic alert logic and are preserved for baseline hardware bring-up.

## Web app and VS Code

Open `StrideGuard.code-workspace` for the whole repository. Its default terminal opens in `app/`. With Node.js 24 LTS installed:

```sh
npm ci
npm run dev
```

The workspace also provides app build/test tasks and browser debugging. See the [desktop development guide](app/VS_CODE.md) and [app data format](app/README.md).

## Repository cleanup

The nine early component-only sketches were removed from the current tree. Their source remains in Git history. The two full hardware-test sketches were moved into Arduino-compatible directories without changing their contents, and the active V2 deployment sources live in `Foot pod/`, `Wrist unit/`, and `StrideGuard App/`. Keep repository filenames, code, comments, documentation, and workspace configuration in English.
