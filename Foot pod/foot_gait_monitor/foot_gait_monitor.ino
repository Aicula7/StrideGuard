#include <Arduino.h>
#include <Wire.h>
#include <Adafruit_LSM6DS3TRC.h>
#include <BLEDevice.h>
#include <BLE2902.h>
#include <esp_system.h>
#include <freertos/FreeRTOS.h>
#include <freertos/queue.h>
#include <freertos/task.h>
#include <atomic>
#include "GaitEventProtocol.h"
#include "GaitMonitor.h"
#include "WalkingConfig.h"

Adafruit_LSM6DS3TRC imu;
GaitMonitor::Detector detector;

BLECharacteristic* events = nullptr;
QueueHandle_t priorityQueue = nullptr, rawQueue = nullptr, commandQueue = nullptr;

std::atomic<bool> connected(false), restartAdvertising(false);
std::atomic<uint32_t> txDrops(0);

uint32_t bootSession = 0, eventSequence = 0, sampleGaps = 0, badSamples = 0;
uint32_t lastSampleMs = 0, lastRawMs = 0, lastStatusMs = 0, settleStartMs = 0, lastAdvKickMs = 0;
uint32_t lastAcceptedContactMs = 0;
char rollAxis = DefaultRollAxis;
bool rollAxisManuallySet = false;
bool rollConfirmed = DefaultRollAxisConfirmed, monitoring = true, settled = false;
bool wasConnected = false;
bool imuReady = false;

float gyroBiasX = 0.0f, gyroBiasY = 0.0f, gyroBiasZ = 0.0f;
float gravUnitX = 0.0f, gravUnitY = 0.0f, gravUnitZ = 1.0f;
double gyroSumX = 0.0, gyroSumY = 0.0, gyroSumZ = 0.0;
double accSumX = 0.0, accSumY = 0.0, accSumZ = 0.0;
double gyroEnergyX = 0.0, gyroEnergyY = 0.0, gyroEnergyZ = 0.0;
uint32_t settleSamples = 0;
constexpr uint32_t MinContactRefractoryMs = 680; // Prevents double-bounce step inflation on one foot

static_assert(DefaultRollAxis == 'x' || DefaultRollAxis == 'y' || DefaultRollAxis == 'z', "Invalid default axis");

bool initImu() {
  if (imu.begin_I2C(0x6A, &Wire) || imu.begin_I2C(0x6B, &Wire)) {
    imu.setAccelRange(LSM6DS_ACCEL_RANGE_8_G);
    imu.setGyroRange(LSM6DS_GYRO_RANGE_2000_DPS);
    imu.setAccelDataRate(LSM6DS_RATE_104_HZ);
    imu.setGyroDataRate(LSM6DS_RATE_104_HZ);
    return true;
  }
  return false;
}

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
    GaitEvents::u16(detector.impactThresholdG() * 100),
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
      vTaskDelay(pdMS_TO_TICKS(12));
    } else {
      vTaskDelay(pdMS_TO_TICKS(5));
    }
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
  gyroEnergyX = gyroEnergyY = gyroEnergyZ = 0.0;
  settleSamples = 0;
}

void handleCommand(char c) {
  if (c == '\r' || c == '\n' || c == ' ') return;
  bool accepted = true;
  switch (c) {
    case 'x': case 'y': case 'z':
      rollAxis = c;
      rollAxisManuallySet = true;
      rollConfirmed = true;
      detector.interrupt();
      break;
    case '1':
      detector.setSensitivity(GaitMonitor::Sensitivity::Conservative);
      break;
    case '2':
      detector.setSensitivity(GaitMonitor::Sensitivity::Balanced);
      break;
    case '3':
      detector.setSensitivity(GaitMonitor::Sensitivity::Sensitive);
      break;
    case 'r':
      detector.reset();
      rollAxisManuallySet = false;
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

  if (rawQueue) xQueueReset(rawQueue);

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
  if (c != 'x' && c != 'y' && c != 'z') {
    publishBaseline();
  }
}

void sendAlert(GaitEvents::Kind kind, uint32_t time, uint16_t primary, int16_t secondary) {
  if (!detector.calibrated()) return;
  auto p = GaitEvents::make(kind, time);
  p.data.alert = {bootSession, ++eventSequence, primary, secondary};
  enqueue(p);
}

void setup() {
  Serial.setTxTimeoutMs(0);
  Serial.begin(115200);
  delay(800);

  BLEDevice::init("StrideGuard_Foot_Gait_V2");
  bootSession = esp_random();
  if (bootSession == 0) bootSession = 1;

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
  BLEDevice::startAdvertising();


  Wire.begin();
  Wire.setClock(400000);
  for (int attempt = 0; attempt < 10; ++attempt) {
    if (initImu()) {
      imuReady = true;
      break;
    }
    delay(100);
  }

  priorityQueue = xQueueCreate(32, sizeof(GaitEvents::Packet));
  rawQueue = xQueueCreate(8, sizeof(GaitEvents::Packet));
  commandQueue = xQueueCreate(16, sizeof(char));
  if (!priorityQueue || !rawQueue || !commandQueue) {
    for (;;) delay(1000);
  }

  if (xTaskCreate(transmitTask, "gait_tx", 4096, nullptr, 1, nullptr) != pdPASS) {
    for (;;) delay(1000);
  }
}

void loop() {
  const uint32_t now = millis();

  if (restartAdvertising.exchange(false)) {
    BLEDevice::startAdvertising();
    lastAdvKickMs = now;
  }

  if (!imuReady) {
    imuReady = initImu();
    if (!imuReady) {
      delay(50);
      return;
    }
  }

  const bool linked = connected.load();
  if (linked != wasConnected) {
    wasConnected = linked;
    detector.interrupt();
    if (linked) {
      settleStartMs = now;
      settled = false;
      lastStatusMs = now;
      lastAcceptedContactMs = 0;
      resetSettleAccumulators();
      publishStatus();
    } else {
      xQueueReset(rawQueue);
      xQueueReset(priorityQueue);
      xQueueReset(commandQueue);
      settled = false;
      BLEDevice::startAdvertising();
      lastAdvKickMs = now;
    }
  }

  char c;
  while (xQueueReceive(commandQueue, &c, 0) == pdTRUE) handleCommand(c);

  if (!linked) {
    if (now - lastAdvKickMs >= 2000) {
      lastAdvKickMs = now;
      BLEDevice::startAdvertising();
    }
    delay(5);
    return;
  }

  if (now - lastStatusMs >= 1000) {
    lastStatusMs = now;
    publishStatus();
    publishBaseline();
  }

  if (now - lastSampleMs < SamplePeriodMs) { delay(1); return; }
  lastSampleMs = now;

  sensors_event_t acceleration, angularRate, temperature;
  if (!imu.getEvent(&acceleration, &angularRate, &temperature)) {
    ++badSamples;
    detector.interrupt();
    return;
  }
  const auto& a = acceleration.acceleration;
  const auto& w = angularRate.gyro;
  if (!std::isfinite(a.x) || !std::isfinite(a.y) || !std::isfinite(a.z) ||
      !std::isfinite(w.x) || !std::isfinite(w.y) || !std::isfinite(w.z)) {
    ++badSamples;
    detector.interrupt();
    return;
  }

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
      publishStatus();
      publishBaseline();
    }
    return;
  }

  const float corrWx = w.x - gyroBiasX;
  const float corrWy = w.y - gyroBiasY;
  const float corrWz = w.z - gyroBiasZ;

  const float magnitude = std::sqrt(a.x * a.x + a.y * a.y + a.z * a.z) / GaitMonitor::Gravity;
  if (std::fabs(magnitude - 1.0f) < 0.25f) {
    const float aNorm = std::sqrt(a.x * a.x + a.y * a.y + a.z * a.z);
    if (aNorm > 1.0f) {
      constexpr float GravAlpha = 0.04f;
      gravUnitX = (1.0f - GravAlpha) * gravUnitX + GravAlpha * (a.x / aNorm);
      gravUnitY = (1.0f - GravAlpha) * gravUnitY + GravAlpha * (a.y / aNorm);
      gravUnitZ = (1.0f - GravAlpha) * gravUnitZ + GravAlpha * (a.z / aNorm);
      const float uNorm = std::sqrt(gravUnitX * gravUnitX + gravUnitY * gravUnitY + gravUnitZ * gravUnitZ);
      if (uNorm > 0.1f) {
        gravUnitX /= uNorm;
        gravUnitY /= uNorm;
        gravUnitZ /= uNorm;
      }
    }
  }

  if (!detector.calibrated() && !rollAxisManuallySet) {
    gyroEnergyX += std::fabs(corrWx);
    gyroEnergyY += std::fabs(corrWy);
    gyroEnergyZ += std::fabs(corrWz);
  }

  constexpr float DegPerRad = 57.29578f;
  // Stream Raw trace at 10 Hz (100 ms) matching wrist forward rate to prevent battery RF drops
  if (now - lastRawMs >= 100) {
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

  const float verticalG = std::fabs(a.x * gravUnitX + a.y * gravUnitY + a.z * gravUnitZ) / GaitMonitor::Gravity;

  float lateralG = 0.0f;
  if (rollAxis == 'x') {
    lateralG = (a.y * gravUnitZ - a.z * gravUnitY) / GaitMonitor::Gravity;
  } else if (rollAxis == 'y') {
    lateralG = (a.z * gravUnitX - a.x * gravUnitZ) / GaitMonitor::Gravity;
  } else {
    lateralG = (a.x * gravUnitY - a.y * gravUnitX) / GaitMonitor::Gravity;
  }
  const float clampedLat = std::max(-1.0f, std::min(1.0f, lateralG));
  const float gravityRollDeg = std::asin(clampedLat) * DegPerRad;

  const bool clipped = std::max({std::fabs(a.x), std::fabs(a.y), std::fabs(a.z)}) >= 7.84f * GaitMonitor::Gravity ||
                       std::max({std::fabs(corrWx), std::fabs(corrWy), std::fabs(corrWz)}) * DegPerRad >= 1960;

  const auto result = detector.observe(now, magnitude, verticalG, rollDps, gravityRollDeg, clipped, rollConfirmed, isTurning);
  if (result.gap) ++sampleGaps;

  if (!result.contact && result.airborneRollAlert && detector.calibrated()) {
    sendAlert(GaitEvents::SuddenRoll, result.contactMs,
              GaitEvents::u16(result.rollPeakDps), GaitEvents::i16(result.rollAngleDeg * 10));
    return;
  }

  if (!result.contact) return;

  if (lastAcceptedContactMs != 0 && (result.contactMs - lastAcceptedContactMs) < MinContactRefractoryMs) {
    return;
  }
  lastAcceptedContactMs = result.contactMs;

  if (detector.calibrated()) {
    if (result.suddenRoll) {
      sendAlert(GaitEvents::SuddenRoll, result.contactMs,
                GaitEvents::u16(result.rollPeakDps), GaitEvents::i16(result.rollAngleDeg * 10));
    }
    if (result.hardLanding) {
      sendAlert(GaitEvents::HardLanding, result.contactMs,
                GaitEvents::u16(result.peakImpactG * 100), GaitEvents::i16(detector.impactThresholdG() * 100));
    }
    if (result.timingAlert) {
      sendAlert(GaitEvents::Timing, result.contactMs,
                result.strideMs, GaitEvents::i16(detector.baselineStrideMs()));
    }
  }

  uint16_t flags = (result.clipped ? GaitEvents::Clipped : 0) |
                   (result.suddenRoll ? GaitEvents::RollAlert : 0) |
                   (result.hardLanding ? GaitEvents::ImpactAlert : 0) |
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

  if (result.baselineReady) {
    if (!rollAxisManuallySet) {
      const float absGx = std::fabs(gravUnitX);
      const float absGy = std::fabs(gravUnitY);
      const float absGz = std::fabs(gravUnitZ);
      char bestAxis = rollAxis;
      double lowestEnergy = 1e30;
      if (absGx < 0.75f && gyroEnergyX < lowestEnergy) { lowestEnergy = gyroEnergyX; bestAxis = 'x'; }
      if (absGy < 0.75f && gyroEnergyY < lowestEnergy) { lowestEnergy = gyroEnergyY; bestAxis = 'y'; }
      if (absGz < 0.75f && gyroEnergyZ < lowestEnergy) { lowestEnergy = gyroEnergyZ; bestAxis = 'z'; }
      rollAxis = bestAxis;
    }
    publishStatus();
    publishBaseline();
  }
}
