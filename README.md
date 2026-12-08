# StrideGuard

ECE 590 (Ubiquitous Computing) wearable gait-monitoring prototype: a shoe-mounted IMU and Seeed XIAO ESP32-C3 send compact 20-byte binary telemetry over BLE to an Adafruit Feather ESP32-S3 wrist gateway with a DRV2605L haptic driver. The system learns a personalized gait baseline on-device, triggers differentiated haptic alerts upon sustained deviations or impacts, and streams live telemetry to the native StrideGuard iOS app for real-time graphing and persistent session tracking.

## Repository contents

| Path | Purpose | Details |
| --- | --- | --- |
| `Foot pod/foot_gait_monitor/` | Shoe-mounted V2 foot pod firmware (`foot_gait_monitor.ino` and headers) | 100 Hz IMU acquisition, on-device 20-stride baseline engine, cold-boot I2C retry for LiPo power, `+9 dBm` (`ESP_PWR_LVL_P9`) BLE TX power, and FreeRTOS priority queues |
| `Wrist unit/wrist_gait_monitor.ino` | Dual-role BLE wrist gateway and haptic controller firmware | Connects to the foot pod over BLE, drives 1/2/3-pulse DRV2605L haptic alerts, and relays 20-byte V2 telemetry to the iOS app |
| `StrideGuard App/` | Native iOS application (`ContentView.swift`, `MyApp.swift`, `GaitV2Parser.swift`) | SwiftUI, Charts, and CoreBluetooth dashboard with `30s`/`1m`/`5m`/`All` dynamic-Y live graphing, permanent calibration lock, and JSON disk persistence |
| `.gitignore` | Git ignore rules | Excludes macOS metadata, Xcode build/user caches, and compiled firmware artifacts |
| `README.md` | Project documentation | Hardware wiring, BLE protocol summary, setup, and shoe-mounted testing procedure |

## Hardware overview

### 1. Foot pod
* **Microcontroller:** Seeed Studio XIAO ESP32-C3
* **IMU:** Adafruit LSM6DS3TRC (6-DOF accelerometer/gyroscope at I2C address `0x6A`, `±8g`, `±2000 dps`, 104 Hz ODR)
* **Wiring (I2C at 400 kHz):** `SDA -> D4`, `SCL -> D5`, `3V3 -> VIN`, `GND -> GND`
* **Power & Mounting:** Powered by a 3.7 V LiPo battery (or USB-C during flashing). Mount inside a non-conductive 3D-printed shoe enclosure (PLA/PETG/TPU, avoiding carbon-fiber or metallic filaments) over the shoe laces/instep with the XIAO ceramic chip antenna facing upward/outward and kept clear of the LiPo battery pouch.

### 2. Wrist unit
* **Microcontroller:** Adafruit Feather ESP32-S3 (No PSRAM)
* **Haptic Driver:** Adafruit DRV2605L connected to the board's default I2C pins
* **Power:** 3.7 V LiPo battery or USB-C

## BLE V2 binary protocol

All telemetry exchanged across the foot pod, wrist gateway, and iOS app uses a fixed 20-byte packed struct (`magic = 0x5347` / `"SG"`, `version = 2`):

| Packet Kind | ID | Purpose |
| --- | --- | --- |
| `Raw` | `1` | 50 Hz downsampled 6-axis IMU trace (milli-g and 0.1 deg/s) |
| `Contact` | `2` | Per-stride summary: stride interval (ms), peak impact (centi-g), roll peak (dps), roll angle (0.1 deg), flags, and baseline progress |
| `Baseline` | `3` | Learned personal baseline: stride center (ms), tolerance (ms), and impact threshold (centi-g) |
| `Status` | `4` | 1 Hz heartbeat: boot session ID, state flags, and drop/gap diagnostics |
| `Timing` | `5` | Timing deviation alert (1 haptic pulse) |
| `HardLanding` | `6` | Hard landing alert (2 haptic pulses) |
| `SuddenRoll` | `7` | Suspected sudden roll alert (3 haptic pulses) |
| `Ack` | `8` | Command acknowledgement with updated state flags and baseline progress |

### Phone BLE GATT bridge (Wrist unit to iOS app)
* **Advertised Name:** `StrideGuard_Wrist_Gait_V2`
* **Service UUID:** `87654321-4321-4321-4321-BA0987654321`
* **Notify Characteristic UUID:** `FEDCBAFE-4321-4321-4321-FEDCBAFEDCBA`

## Setup and upload

Keep the foot pod and wrist unit sketches independent with all required headers in their respective sketch folders.

### 1. Upload the foot pod firmware
1. Open `Foot pod/foot_gait_monitor/foot_gait_monitor.ino` in Arduino IDE.
2. Select board **XIAO_ESP32C3** and its serial port.
3. Click **Upload**. Once flashed, disconnect USB to run untethered on LiPo battery power (cold-boot I2C retries and `ESP_PWR_LVL_P9` TX power are enabled automatically).

### 2. Upload the wrist unit firmware
1. Open `Wrist unit/wrist_gait_monitor.ino` in Arduino IDE.
2. Select board **Adafruit Feather ESP32-S3 No PSRAM** and set **Tools > USB CDC On Boot** to **Enabled**.
3. Click **Upload**. If monitoring over USB at **115200 baud**, verify that the wrist starts advertising `StrideGuard_Wrist_Gait_V2`.

### 3. Build and run the iOS app
1. Open the Xcode project inside `StrideGuard App/` on macOS and select a physical iPhone target (CoreBluetooth requires physical hardware).
2. Confirm Bluetooth access is enabled in iOS **Settings > StrideGuard**.
3. Disconnect and force-close third-party BLE utilities (such as LightBlue or nRF Connect) so they do not occupy the wrist unit's BLE peripheral slot.
4. Build and run (`Cmd + R`). The app automatically scans for, connects to, and subscribes to `StrideGuard_Wrist_Gait_V2`.

## Shoe-mounted testing and calibration

1. **Power on and settle:** Power on the battery-backed foot pod and the wrist unit, then stand still for **3 seconds** (`StartupSettleMs`) until both **Wrist Gateway** and **Foot Sensor (V2)** show **Streaming** in the app. A 12-second packet grace window prevents UI flickering during brief shoe-mounted RF dips.
2. **Start and calibrate:** Choose **Walking** or **Running**, tap **Start Live Session**, and walk steadily for **20 strides** (8 strides in handheld profile). The status pill tracks real stride progress (`CALIBRATING (x/20)`) and locks permanently to **CALIBRATED • WALKING** once the baseline is ready.
3. **Stop and resume behavior:** Standing still for more than 2.5 seconds transitions the badge to **CALIBRATED • STOPPED** while retaining the baseline and session totals. Calibration never reverts back to `CALIBRATING` unless the foot pod is physically power-cycled or explicitly reset.
4. **Haptic and app alerts:**
   * **1 Pulse:** Timing Deviation (sustained stride interval outlier)
   * **2 Pulses:** Hard Landing (peak impact acceleration exceeding personalized threshold)
   * **3 Pulses:** Suspected Sudden Roll (when anatomical roll axis is confirmed)
5. **Live graphing and persistent storage:** Switch the real-time cadence chart between `30s`, `1m`, `5m`, and `All` with automatic dynamic Y-axis scaling. Tap **End** and **Save Session** to write sessions to `Documents/strideguard_sessions_v2.json` so **Session History**, **Trends**, and **7-Day Step Volume** persist after force-closing the app.

### Serial / BLE control commands (115200 baud)
Single-character commands can be sent over USB Serial to either board (the wrist forwards them to the foot pod over BLE):
* `w` / `d` — Select **Walking** profile (20-stride baseline) or **Handheld** profile (8-stride baseline)
* `x` / `y` / `z` — Confirm heel-to-toe roll axis and enable sudden-roll detection (resets baseline)
* `n` — Disable roll detection (resets baseline)
* `r` — Reset baseline calibration
* `p` / `g` — Pause or resume monitoring
* `s` — Request an immediate `Status` and `Baseline` packet refresh

## Troubleshooting

* **App stays on "Scanning" or fails to connect:** Force-close LightBlue or nRF Connect if open, confirm Bluetooth permission is enabled for StrideGuard in iOS Settings, and tap **Scan for Wrist Unit**.
* **Foot pod flickers between "Streaming" and "Connected (Weak RF)" in the shoe enclosure:** Keep the XIAO ceramic antenna clear of the LiPo battery foil, secure I2C leads against heel-strike vibration, and confirm `foot_gait_monitor.ino` is flashed with `ESP_PWR_LVL_P9`.
* **No Serial Monitor output on Feather ESP32-S3:** Verify **Tools > USB CDC On Boot** is **Enabled**, re-select the serial port after flashing, and press the board's **RST** button once.

## Repository cleanup

Earlier component bring-up sketches, hand-motion bench demos, synthetic algorithm simulations, and the legacy web dashboard prototype were removed from the active tree to keep the repository focused on the deployable V2 system (`Foot pod/`, `Wrist unit/`, and `StrideGuard App/`). All prior development work remains accessible in Git history. Keep repository filenames, code, comments, and documentation in English.
