#include <Arduino.h>
#include <Wire.h>
#include <Adafruit_LSM6DS3TRC.h>
#include <BLEDevice.h>
#include <BLE2902.h>
#include <esp_system.h>
#include <esp_bt.h>
#include <freertos/FreeRTOS.h>
#include <freertos/queue.h>
#include <freertos/task.h>
#include <atomic>
#include "GaitEventProtocol.h"
#include "GaitMonitor.h"
#include "WalkingConfig.h"
#include "ReliableAlerts.h"

Adafruit_LSM6DS3TRC imu;
GaitMonitor::Detector detector;
ReliableAlerts::Detector alertDetector;

BLECharacteristic* events = nullptr;
QueueHandle_t priorityQueue = nullptr, rawQueue = nullptr, commandQueue = nullptr;

std::atomic<bool> connected(false), restartAdvertising(false);
std::atomic<uint32_t> txDrops(0);

uint32_t bootSession = 0, eventSequence = 0, sampleGaps = 0, badSamples = 0;
uint32_t lastSampleMs = 0, lastRawMs = 0, lastStatusMs = 0, settleStartMs = 0;
uint32_t lastAcceptedContactMs = 0;
uint32_t localSamples = 0, offlineAlerts = 0;
char rollAxis = DefaultRollAxis;
bool rollConfirmed = DefaultRollAxisConfirmed, monitoring = true, settled = false;
bool wasConnected = false;

// Zero-velocity gyroscope bias & gravity vertical-axis calibration
float gyroBiasX = 0.0f, gyroBiasY = 0.0f, gyroBiasZ = 0.0f;
float gravUnitX = 0.0f, gravUnitY = 0.0f, gravUnitZ = 1.0f;
double gyroSumX = 0.0, gyroSumY = 0.0, gyroSumZ = 0.0;
double accSumX = 0.0, accSumY = 0.0, accSumZ = 0.0;
uint32_t settleSamples = 0;
constexpr uint32_t MinContactRefractoryMs = 450;

static_assert(DefaultRollAxis == 'x' || DefaultRollAxis == 'y' || DefaultRollAxis == 'z', "Invalid default axis");

uint16_t stateFlags() {
  return (monitoring ? GaitEvents::Running : 0) |
         (detector.calibrated() ? GaitEvents::Ready : 0) |
         (rollConfirmed ? GaitEvents::AxisConfirmed : 0) |
         (detector.profile() == GaitMonitor::Profile::Handheld ? GaitEvents::Handheld : 0) |
         (!settled ? GaitEvents::Waiting : 0) |
         (rollAxis == 'y' ? GaitEvents::AxisY : rollAxis == 'z' ? GaitEvents::AxisZ : 0);
}

void enqueue(const GaitEvents::Packet& packet, bool raw = false) {
  if (!connected.load()) return;
  if (xQueueSend(raw ? rawQueue : priorityQueue, &packet, 0) != pdTRUE) {
    txDrops.fetch_add(1);
  }
}

void publishStatus() {
  auto p = GaitEvents::make(GaitEvents::Status, millis());
  p.data.status = {
    bootSession,
    stateFlags(),
    GaitEvents::u16(sampleGaps),
    GaitEvents::u16(badSamples),
    GaitEvents::u16(txDrops.load())
  };
  enqueue(p);
}

void publishBaseline() {
  if (!detector.calibrated()) return;
  auto p = GaitEvents::make(GaitEvents::Baseline, millis());
  p.data.baseline = {
    bootSession,
    GaitEvents::u16(detector.baselineStrideMs()),
    GaitEvents::u16(detector.strideToleranceMs()),
    GaitEvents::u16(ReliableAlerts::ImpactTriggerG * 100),
    stateFlags()
  };
  enqueue(p);
}

void transmitTask(void*) {
  GaitEvents::Packet p;
  for (;;) {
    if (connected.load() &&
        (xQueueReceive(priorityQueue, &p, 0) == pdTRUE || xQueueReceive(rawQueue, &p, 0) == pdTRUE)) {
      events->setValue(reinterpret_cast<uint8_t*>(&p), sizeof(p));
      events->notify();
    }
    vTaskDelay(pdMS_TO_TICKS(5) > 0 ? pdMS_TO_TICKS(5) : 1);
  }
}

class FootCallbacks : public BLEServerCallbacks {
  void onConnect(BLEServer*) override { connected.store(true); }
  void onDisconnect(BLEServer*) override {
    connected.store(false);
    restartAdvertising.store(true);
  }
};

class ControlCallbacks : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic* characteristic) override {
    auto value = characteristic->getValue();
    for (size_t i = 0; i < value.length(); ++i) {
      const char c = value[i];
      if (xQueueSend(commandQueue, &c, 0) != pdTRUE) txDrops.fetch_add(1);
    }
  }
};

void resetSettleAccumulators() {
  gyroSumX = gyroSumY = gyroSumZ = 0.0;
  accSumX = accSumY = accSumZ = 0.0;
  settleSamples = 0;
}

void handleCommand(char c) {
  if (c == '\r' || c == '\n' || c == ' ') return;
  bool accepted = true;
  if (c == 'r' || c == 'w' || c == 'd' || c == 'x' || c == 'y' || c == 'z' || c == 'n') alertDetector.reset();
  if (c == 'p' || c == 'g') alertDetector.interrupt();
  switch (c) {
    case 'x': case 'y': case 'z':
      rollAxis = c;
      rollConfirmed = true;
      detector.interrupt(); // Keep existing calibrated stride/impact baseline intact
      break;
    case 'r':
      detector.reset();
      resetSettleAccumulators();
      settleStartMs = millis();
      settled = false;
      break;
    case 'g': detector.interrupt(); monitoring = true; break;
    case 'p': detector.interrupt(); monitoring = false; break;
    case 'w': detector.setProfile(GaitMonitor::Profile::Walking); break;
    case 'd': detector.setProfile(GaitMonitor::Profile::Handheld); break;
    case 'n': rollConfirmed = false; detector.interrupt(); break;
    case 's': break;
    default: accepted = false;
  }
  auto p = GaitEvents::make(GaitEvents::Ack, millis());
  p.data.ack = {
    bootSession,
    static_cast<uint8_t>(c),
    static_cast<uint8_t>(accepted),
    stateFlags(),
    detector.baselineCount(),
    detector.settings().baselineTarget,
    0
  };
  enqueue(p);
  publishStatus();
  publishBaseline();
  Serial.printf("# CONTROL command=%c accepted=%d axis=%c roll_enabled=%d calibrated=%d\n",
                c, accepted, rollAxis, rollConfirmed, detector.calibrated());
}

void sendAlert(GaitEvents::Kind kind, uint32_t time, uint16_t primary, int16_t secondary) {
  if (kind == GaitEvents::Timing && !detector.calibrated()) return;
  // Impact and roll are independent of the walking baseline.
  auto p = GaitEvents::make(kind, time);
  p.data.alert = {bootSession, ++eventSequence, primary, secondary};
  if (!connected.load()) {
    ++offlineAlerts;
    Serial.printf("# OFFLINE_ALERT kind=%u sequence=%lu (not replayed)\n", static_cast<unsigned>(kind), static_cast<unsigned long>(eventSequence));
  }
  enqueue(p);
}

void setup() {
  Serial.begin(115200);
  delay(250);
  Wire.begin();
  Wire.setClock(400000);

  bool imuOk = false;
  for (int attempt = 0; attempt < 10; ++attempt) {
    if (imu.begin_I2C(0x6A, &Wire)) {
      imuOk = true;
      break;
    }
    delay(100);
  }
  if (!imuOk) {
    for (;;) { Serial.println("# FATAL FOOT_IMU_UNAVAILABLE address=0x6A"); delay(1000); }
  }

  imu.setAccelRange(LSM6DS_ACCEL_RANGE_8_G);
  imu.setGyroRange(LSM6DS_GYRO_RANGE_2000_DPS);
  imu.setAccelDataRate(LSM6DS_RATE_104_HZ);
  imu.setGyroDataRate(LSM6DS_RATE_104_HZ);

  priorityQueue = xQueueCreate(32, sizeof(GaitEvents::Packet));
  rawQueue = xQueueCreate(8, sizeof(GaitEvents::Packet));
  commandQueue = xQueueCreate(16, sizeof(char));
  if (!priorityQueue || !rawQueue || !commandQueue) {
    Serial.println("# FATAL QUEUE_ALLOCATION_FAILED"); for (;;) delay(1000);
  }

  bootSession = esp_random();

  BLEDevice::init("StrideGuard_Foot_Gait_V2");
  esp_ble_tx_power_set(ESP_BLE_PWR_TYPE_DEFAULT, ESP_PWR_LVL_P6);
  esp_ble_tx_power_set(ESP_BLE_PWR_TYPE_ADV, ESP_PWR_LVL_P6);
  esp_ble_tx_power_set(ESP_BLE_PWR_TYPE_CONN_HDL0, ESP_PWR_LVL_P6);

  auto* server = BLEDevice::createServer();
  server->setCallbacks(new FootCallbacks());
  auto* service = server->createService(GaitEvents::ServiceUuid);
  events = service->createCharacteristic(GaitEvents::CharacteristicUuid, BLECharacteristic::PROPERTY_NOTIFY);
  events->addDescriptor(new BLE2902());
  auto* control = service->createCharacteristic(GaitEvents::ControlUuid, BLECharacteristic::PROPERTY_WRITE);
  control->setCallbacks(new ControlCallbacks());
  service->start();

  auto* advertising = BLEDevice::getAdvertising();
  advertising->addServiceUUID(GaitEvents::ServiceUuid);
  advertising->setScanResponse(true);
  advertising->setMinPreferred(0x06);
  advertising->setMaxPreferred(0x12);
  BLEDevice::startAdvertising();

  if (xTaskCreate(transmitTask, "gait_tx", 4096, nullptr, 1, nullptr) != pdPASS) {
    Serial.println("# FATAL TX_TASK_FAILED"); for (;;) delay(1000);
  }
  settleStartMs = millis();
  resetSettleAccumulators();
  Serial.println("# READY build=YUNZHE_RELIABLE_STAGE2; stand still for 3 seconds; sampling independent of BLE.");
}

void loop() {
  if (restartAdvertising.exchange(false)) BLEDevice::startAdvertising();

  const bool linked = connected.load();
  if (linked != wasConnected) {
    wasConnected = linked;
    if (linked) {
      publishStatus();
      publishBaseline();
      Serial.println("# LINK connected; acquisition continues.");
    } else {
      xQueueReset(rawQueue);
      xQueueReset(priorityQueue);
      xQueueReset(commandQueue);
      Serial.println("# LINK disconnected; acquisition continues locally; offline packets are not replayed.");
    }
  }

  while (Serial.available()) handleCommand(static_cast<char>(Serial.read()));
  char c;
  while (xQueueReceive(commandQueue, &c, 0) == pdTRUE) handleCommand(c);

  const uint32_t now = millis();

  if (now - lastStatusMs >= 1000) {
    lastStatusMs = now;
    publishStatus();
    publishBaseline();
    Serial.printf("# FOOT_HEALTH linked=%d settled=%d monitoring=%d samples=%lu baseline=%u/%u gaps=%lu bad=%lu tx_drops=%lu offline_alerts=%lu\n", linked, settled, monitoring, static_cast<unsigned long>(localSamples), static_cast<unsigned>(detector.baselineCount()), static_cast<unsigned>(detector.settings().baselineTarget), static_cast<unsigned long>(sampleGaps), static_cast<unsigned long>(badSamples), static_cast<unsigned long>(txDrops.load()), static_cast<unsigned long>(offlineAlerts));
  }

  if (now - lastSampleMs < SamplePeriodMs) { delay(1); return; }
  lastSampleMs = now;

  sensors_event_t acceleration, angularRate, temperature;
  if (!imu.getEvent(&acceleration, &angularRate, &temperature)) {
    ++badSamples;
    detector.interrupt();
    alertDetector.interrupt();
    return;
  }
  const auto& a = acceleration.acceleration;
  const auto& w = angularRate.gyro;
  if (!std::isfinite(a.x) || !std::isfinite(a.y) || !std::isfinite(a.z) ||
      !std::isfinite(w.x) || !std::isfinite(w.y) || !std::isfinite(w.z)) {
    ++badSamples;
    detector.interrupt();
    alertDetector.interrupt();
    return;
  }

  ++localSamples;

  // Standstill calibration: measures gyro zero-bias and vertical gravity unit vector
  if (!settled) {
    gyroSumX += w.x;
    gyroSumY += w.y;
    gyroSumZ += w.z;
    accSumX += a.x;
    accSumY += a.y;
    accSumZ += a.z;
    ++settleSamples;

    if (now - settleStartMs >= StartupSettleMs) {
      if (settleSamples > 0) {
        gyroBiasX = static_cast<float>(gyroSumX / settleSamples);
        gyroBiasY = static_cast<float>(gyroSumY / settleSamples);
        gyroBiasZ = static_cast<float>(gyroSumZ / settleSamples);

        const float gx = static_cast<float>(accSumX / settleSamples);
        const float gy = static_cast<float>(accSumY / settleSamples);
        const float gz = static_cast<float>(accSumZ / settleSamples);
        const float gNorm = std::sqrt(gx * gx + gy * gy + gz * gz);
        if (gNorm > 1.0f) {
          gravUnitX = gx / gNorm;
          gravUnitY = gy / gNorm;
          gravUnitZ = gz / gNorm;
        }
      }
      settled = true;
      detector.interrupt();
      alertDetector.interrupt();
      publishStatus();
      publishBaseline();
      Serial.printf("# CALIBRATION gyro_bias=(%.4f,%.4f,%.4f) grav_unit=(%.2f,%.2f,%.2f)\n",
                    gyroBiasX, gyroBiasY, gyroBiasZ, gravUnitX, gravUnitY, gravUnitZ);
    }
    return;
  }

  const float corrWx = w.x - gyroBiasX;
  const float corrWy = w.y - gyroBiasY;
  const float corrWz = w.z - gyroBiasZ;

  constexpr float DegPerRad = 57.29578f;
  if (now - lastRawMs >= RawPeriodMs) {
    lastRawMs = now;
    auto p = GaitEvents::make(GaitEvents::Raw, now);
    p.data.raw = {
      GaitEvents::i16(a.x / GaitMonitor::Gravity * 1000),
      GaitEvents::i16(a.y / GaitMonitor::Gravity * 1000),
      GaitEvents::i16(a.z / GaitMonitor::Gravity * 1000),
      GaitEvents::i16(corrWx * DegPerRad * 10),
      GaitEvents::i16(corrWy * DegPerRad * 10),
      GaitEvents::i16(corrWz * DegPerRad * 10)
    };
    enqueue(p, true);
  }

  if (!monitoring) return;

  const float rollDps = (rollAxis == 'x' ? corrWx : rollAxis == 'y' ? corrWy : corrWz) * DegPerRad;
  const float yawDps = std::fabs(corrWx * gravUnitX + corrWy * gravUnitY + corrWz * gravUnitZ) * DegPerRad;
  const bool isTurning = yawDps >= TurnYawSuppressionDps;

  const float magnitude = std::sqrt(a.x * a.x + a.y * a.y + a.z * a.z) / GaitMonitor::Gravity;
  const float verticalG = std::fabs(a.x * gravUnitX + a.y * gravUnitY + a.z * gravUnitZ) / GaitMonitor::Gravity;

  const bool clipped = std::max({std::fabs(a.x), std::fabs(a.y), std::fabs(a.z)}) >= 7.84f * GaitMonitor::Gravity ||
                       std::max({std::fabs(corrWx), std::fabs(corrWy), std::fabs(corrWz)}) * DegPerRad >= 1960;

  // Dedicated walking-event detector: no baseline gate or contact window.
  const auto alert = alertDetector.observe(now, magnitude, rollDps, clipped, rollConfirmed);
  if (alert.hardLanding) {
    Serial.printf("# FOOT_ALERT HARD_LANDING g=%.2f threshold=%.2f\n", alert.impactG, ReliableAlerts::ImpactTriggerG);
    sendAlert(GaitEvents::HardLanding, now, GaitEvents::u16(alert.impactG * 100),
              GaitEvents::i16(ReliableAlerts::ImpactTriggerG * 100));
  }
  if (alert.suddenRoll) {
    Serial.printf("# FOOT_ALERT SUDDEN_ROLL rate=%.1f angle=%.1f axis=%c\n", alert.rollDps, alert.rollDeg, rollAxis);
    sendAlert(GaitEvents::SuddenRoll, now, GaitEvents::u16(alert.rollDps),
              GaitEvents::i16(alert.rollDeg * 10));
  }

  // Retain existing contact/stride/baseline statistics. Disable the legacy
  // roll trigger so it cannot reset timing or produce duplicate alerts.
  const auto result = detector.observe(now, magnitude, verticalG, rollDps, clipped, false, isTurning);
  if (result.gap) ++sampleGaps;

  if (!result.contact) return;

  if (lastAcceptedContactMs != 0 && (result.contactMs - lastAcceptedContactMs) < MinContactRefractoryMs) {
    return;
  }
  lastAcceptedContactMs = result.contactMs;

  if (detector.calibrated()) {
    // Only the dedicated detector emits impact and roll events.
    if (result.timingAlert) {
      sendAlert(GaitEvents::Timing, result.contactMs,
                result.strideMs, GaitEvents::i16(detector.baselineStrideMs()));
    }
  }

  uint16_t flags = (result.clipped ? GaitEvents::Clipped : 0) |
                   // Impact/roll are represented by their dedicated alert packets.
                   (result.timingAlert ? GaitEvents::TimingAlert : 0) |
                   (result.intervalValid ? GaitEvents::ValidInterval : 0) |
                   (result.baselineAccepted ? GaitEvents::BaselineAccepted : 0) |
                   (detector.calibrated() ? GaitEvents::Calibrated : 0) |
                   (result.strideOutlier ? GaitEvents::TimingOutlier : 0) |
                   (rollConfirmed ? GaitEvents::RollEnabled : 0) |
                   (result.timingActive ? GaitEvents::TimingActive : 0);

  auto p = GaitEvents::make(GaitEvents::Contact, result.contactMs);
  p.data.contact = {
    result.strideMs,
    GaitEvents::u16(result.peakImpactG * 100),
    GaitEvents::u16(result.rollPeakDps),
    GaitEvents::i16(result.rollAngleDeg * 10),
    flags,
    detector.baselineCount(),
    static_cast<uint8_t>(result.timingWindowCount | (result.timingOutliers << 4))
  };
  enqueue(p);

  if (result.baselineReady) publishBaseline();
}
