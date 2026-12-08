#pragma once

#include <algorithm>
#include <cmath>
#include <stdint.h>

namespace GaitMonitor {

constexpr float Gravity = 9.80665f;
constexpr uint8_t MaxBaselineIntervals = 10;
constexpr uint32_t MaximumSampleGapMs = 25;

enum class Profile { Walking, Handheld };
enum class Sensitivity { Conservative, Balanced, Sensitive };

struct Settings {
  uint8_t baselineTarget;
  uint32_t minimumStrideMs;
  uint32_t maximumStrideMs;
  float contactG;
  float rearmG;
  float impactMarginG;
  float impactMultiplier;
  float minHardLandingG;
  float minShockEnergyG2Ms;
  float rollRateDps;
  float rollAngleDeg;
  float airborneRollDeg;
  float airborneRateDps;
  uint32_t beforeContactMs;
  uint32_t afterContactMs;
};

// Tuned for single-foot top-of-shoe mount:
// - 10-stride baseline (20 total steps) locks calibration cleanly in ~10-12 seconds
// - minimumStrideMs=700ms prevents double-counting bounce impacts as extra steps
// - rollRateDps=240°/s & rollAngleDeg=26.0° (3 samples) eliminate normal-step roll false positives
constexpr Settings WalkingSettings = {
    MaxBaselineIntervals, 700, 2200, 1.45f, 1.08f, 0.85f, 1.50f, 2.55f, 38.0f, 240.0f, 26.0f, 35.0f, 270.0f, 40, 130};
constexpr Settings HandheldSettings = {
    6, 650, 3500, 1.20f, 1.08f, 0.35f, 1.30f, 1.70f, 15.0f, 130.0f, 18.0f, 26.0f, 170.0f, 60, 180};

struct Result {
  bool contact = false;
  bool airborneRollAlert = false;
  bool clipped = false;
  bool gap = false;
  bool baselineReady = false;
  bool timingAlert = false;
  bool hardLanding = false;
  bool suddenRoll = false;
  bool intervalValid = false;
  bool baselineAccepted = false;
  bool strideOutlier = false;
  bool timingActive = false;
  uint8_t timingWindowCount = 0;
  uint8_t timingOutliers = 0;
  uint32_t contactMs = 0;
  uint16_t strideMs = 0;
  float peakImpactG = 0;
  float rollPeakDps = 0;
  float rollAngleDeg = 0;
};

class Detector {
 public:
  explicit Detector(Profile profile = Profile::Walking) : activeProfile(profile) {}

  void reset() {
    Sensitivity savedSens = activeSensitivity;
    *this = Detector(activeProfile);
    activeSensitivity = savedSens;
  }

  void setProfile(Profile profile) {
    Sensitivity savedSens = activeSensitivity;
    *this = Detector(profile);
    activeSensitivity = savedSens;
  }

  void setSensitivity(Sensitivity sens) {
    activeSensitivity = sens;
    if (calibrated()) {
      recomputeImpactThreshold();
    }
  }

  Sensitivity sensitivity() const { return activeSensitivity; }
  Profile profile() const { return activeProfile; }

  const Settings& settings() const {
    return activeProfile == Profile::Handheld ? HandheldSettings : WalkingSettings;
  }

  void interrupt() {
    haveSample = false;
    haveContact = false;
    contactArmed = false;
    contactPending = false;
    historyCount = 0;
    historyNext = 0;
    hybridRollAngle = 0.0f;
    freeRollPeakDps = 0.0f;
    fastRollSamples = 0;
    clearTiming();
  }

  uint8_t baselineCount() const { return count; }
  bool calibrated() const { return count >= settings().baselineTarget; }
  float baselineStrideMs() const { return strideCenter; }
  float strideToleranceMs() const { return strideTolerance; }
  float impactThresholdG() const { return impactThreshold; }

  Result observe(uint32_t now, float accelerationG, float verticalG, float rollDps,
                 float gravityRollDeg, bool clipped, bool enableRoll = true, bool isTurning = false) {
    Result result;
    rollEnabled = enableRoll;
    const auto& config = settings();
    const float sensScale = sensitivityScale();

    uint32_t elapsed = haveSample ? now - lastSampleMs : 0;
    if (haveSample && elapsed == 0) return result;
    if (haveSample && elapsed > MaximumSampleGapMs) {
      interrupt();
      elapsed = 0;
      result.gap = true;
    }

    const float dtSec = elapsed * 0.001f;
    const float accelError = std::fabs(accelerationG - 1.0f);
    const bool quasiStatic = accelError < 0.15f;

    if (calibrated() && rollEnabled && !clipped && haveSample && dtSec > 0.0f) {
      const float gyroIntegrated = hybridRollAngle + (rollDps * dtSec);
      if (quasiStatic) {
        hybridRollAngle = 0.85f * gyroIntegrated + 0.15f * gravityRollDeg;
      } else {
        hybridRollAngle = gyroIntegrated * 0.96f;
      }

      if (std::fabs(rollDps) >= config.rollRateDps * 0.85f * sensScale) {
        freeRollPeakDps = std::max(freeRollPeakDps, std::fabs(rollDps));
        ++fastRollSamples;
      } else {
        freeRollPeakDps *= 0.78f;
        hybridRollAngle *= 0.90f;
        if (std::fabs(hybridRollAngle) < 6.0f) {
          freeRollPeakDps = 0.0f;
          fastRollSamples = 0;
        }
      }

      const bool clearOfContact = (!haveContact || (now - lastContactMs >= 260));
      if (!contactPending && clearOfContact && !isTurning &&
          std::fabs(hybridRollAngle) >= (config.airborneRollDeg * sensScale) &&
          freeRollPeakDps >= (config.airborneRateDps * sensScale) &&
          fastRollSamples >= 3 &&
          (now - lastAirborneRollMs >= 1100)) {
        lastAirborneRollMs = now;
        result.airborneRollAlert = true;
        result.suddenRoll = true;
        result.contactMs = now;
        result.rollAngleDeg = hybridRollAngle;
        result.rollPeakDps = freeRollPeakDps;
        freeRollPeakDps = 0.0f;
        fastRollSamples = 0;
      }
    } else if (!calibrated()) {
      hybridRollAngle = quasiStatic ? gravityRollDeg : 0.0f;
      freeRollPeakDps = 0.0f;
      fastRollSamples = 0;
    }

    const bool crossed = haveSample && accelerationG >= config.contactG && contactArmed;
    if (accelerationG >= config.contactG) contactArmed = false;
    if (accelerationG <= config.rearmG) contactArmed = true;

    const float activeThreshold = calibrated() ? impactThreshold : config.minHardLandingG;
    const float netExcessG = std::max(0.0f, std::max(accelerationG, verticalG) - 1.0f);

    if (crossed && (!haveContact || now - lastContactMs >= config.minimumStrideMs)) {
      haveContact = true;
      lastContactMs = now;
      contactPending = true;
      peakImpact = accelerationG;
      peakVerticalImpact = verticalG;
      shockEnergyG2Ms = (netExcessG * netExcessG) * static_cast<float>(elapsed);
      highShockFrames = (std::max(accelerationG, verticalG) >= activeThreshold) ? 1 : 0;
      turnFrames = isTurning ? 1 : 0;
      contactClipped = false;
      roll = RollWindow();
      for (uint8_t i = 0; i < historyCount; ++i) {
        const RollSample& sample = history[i];
        const uint32_t age = now - sample.timeMs;
        if (age <= config.beforeContactMs) {
          roll.add(sample, std::min<uint32_t>(sample.elapsedMs, config.beforeContactMs - age),
                   config.rollRateDps * sensScale);
          contactClipped |= sample.clipped;
        }
      }
    }

    RollSample sample = {now, elapsed, rollDps, quasiStatic ? gravityRollDeg : 0.0f, quasiStatic, clipped};
    if (contactPending) {
      const uint32_t age = now - lastContactMs;
      if (age <= config.afterContactMs) {
        peakImpact = std::max(peakImpact, accelerationG);
        peakVerticalImpact = std::max(peakVerticalImpact, verticalG);
        shockEnergyG2Ms += (netExcessG * netExcessG) * static_cast<float>(elapsed);
        if (std::max(accelerationG, verticalG) >= activeThreshold) {
          ++highShockFrames;
        }
        if (isTurning) ++turnFrames;
        contactClipped |= clipped;
        roll.add(sample, elapsed, config.rollRateDps * sensScale);
      }
      if (age >= config.afterContactMs) {
        Result contactResult = finishContact();
        if (calibrated() && result.airborneRollAlert && !contactResult.suddenRoll) {
          contactResult.suddenRoll = true;
          contactResult.rollAngleDeg = result.rollAngleDeg;
          contactResult.rollPeakDps = result.rollPeakDps;
        }
        result = contactResult;
      }
    }
    history[historyNext] = sample;
    historyNext = (historyNext + 1) % HistorySize;
    if (historyCount < HistorySize) ++historyCount;
    haveSample = true;
    lastSampleMs = now;
    return result;
  }

 private:
  static constexpr uint8_t HistorySize = 8;

  struct RollSample {
    uint32_t timeMs;
    uint32_t elapsedMs;
    float rateDps;
    float tiltDeg;
    bool validTilt;
    bool clipped;
  };

  struct RollWindow {
    float angle = 0;
    float maxAbsTiltDeg = 0;
    float signedTiltAtPeak = 0;
    float positivePeak = 0;
    float negativePeak = 0;
    uint8_t fastPositive = 0;
    uint8_t fastNegative = 0;

    void add(const RollSample& sample, uint32_t elapsed, float rateThreshold) {
      angle += sample.rateDps * (elapsed * 0.001f);
      if (sample.validTilt && std::fabs(sample.tiltDeg) > maxAbsTiltDeg) {
        maxAbsTiltDeg = std::fabs(sample.tiltDeg);
        signedTiltAtPeak = sample.tiltDeg;
      }
      positivePeak = std::max(positivePeak, sample.rateDps);
      negativePeak = std::min(negativePeak, sample.rateDps);
      if (sample.rateDps >= rateThreshold) ++fastPositive;
      if (sample.rateDps <= -rateThreshold) ++fastNegative;
    }
  };

  float sensitivityScale() const {
    switch (activeSensitivity) {
      case Sensitivity::Conservative: return 1.22f;
      case Sensitivity::Sensitive:    return 0.80f;
      case Sensitivity::Balanced:
      default:                        return 1.00f;
    }
  }

  Result finishContact() {
    contactPending = false;
    Result result;
    result.contact = true;
    result.contactMs = lastContactMs;
    result.clipped = contactClipped;
    result.peakImpactG = std::max(peakImpact, peakVerticalImpact);
    const float effectiveRollDeg = (std::fabs(roll.signedTiltAtPeak) > std::fabs(roll.angle))
                                       ? roll.signedTiltAtPeak
                                       : roll.angle;
    result.rollAngleDeg = effectiveRollDeg;
    result.rollPeakDps = effectiveRollDeg >= 0 ? roll.positivePeak : -roll.negativePeak;
    if (contactClipped) {
      clearTiming();
      return result;
    }

    const auto& config = settings();
    const float sensScale = sensitivityScale();
    // Require sustained yaw rotation (>= 4 samples = 40 ms) to classify as a pivot turn
    const bool sustainedTurn = (turnFrames >= 4);

    if (calibrated() && !sustainedTurn) {
      const float targetRollDeg = config.rollAngleDeg * sensScale;
      const bool positiveRoll = (roll.angle >= targetRollDeg || roll.signedTiltAtPeak >= targetRollDeg) && roll.fastPositive >= 3;
      const bool negativeRoll = (roll.angle <= -targetRollDeg || roll.signedTiltAtPeak <= -targetRollDeg) && roll.fastNegative >= 3;
      result.suddenRoll = rollEnabled && (positiveRoll || negativeRoll);

      const float combinedPeak = std::max(peakImpact, peakVerticalImpact);
      const bool hasEnergy = shockEnergyG2Ms >= (config.minShockEnergyG2Ms * sensScale);
      const bool sustainedHeavy = (combinedPeak >= impactThreshold && highShockFrames >= 2);
      const bool extremeSpike = (combinedPeak >= (impactThreshold + 0.45f));
      result.hardLanding = hasEnergy && (sustainedHeavy || extremeSpike);
    }

    if (result.suddenRoll) {
      clearTiming();
      return result;
    }

    const uint32_t stride = lastContactMs - timingContactMs;
    const bool validStride = haveTimingContact && stride >= config.minimumStrideMs &&
                             stride <= config.maximumStrideMs;
    if (!validStride) clearTiming();
    timingContactMs = lastContactMs;
    haveTimingContact = true;
    if (!validStride) return result;

    result.strideMs = static_cast<uint16_t>(stride);
    result.intervalValid = true;
    if (!calibrated()) {
      // Accept all valid non-pivot walking strides into baseline so calibration never stalls
      if (!sustainedTurn) {
        result.baselineAccepted = true;
        strides[count] = static_cast<float>(stride);
        impacts[count] = std::max(peakImpact, peakVerticalImpact);
        if (++count >= config.baselineTarget) {
          finishBaseline();
          result.baselineReady = true;
        }
      }
      return result;
    }

    const bool outlier = std::fabs(stride - strideCenter) > strideTolerance;
    result.strideOutlier = outlier;
    timingHistory = static_cast<uint8_t>(((timingHistory << 1) | outlier) & 0x1f);
    if (windowCount < 5) ++windowCount;
    uint8_t outliers = 0;
    for (uint8_t bits = timingHistory; bits; bits >>= 1) outliers += bits & 1;
    if (windowCount == 5 && outliers >= 3 && outlier && !timingAlertActive) {
      timingAlertActive = true;
      result.timingAlert = true;
    }
    if (windowCount == 5 && outliers == 0) timingAlertActive = false;
    result.timingActive = timingAlertActive;
    result.timingWindowCount = windowCount;
    result.timingOutliers = outliers;
    return result;
  }

  void clearTiming() {
    haveTimingContact = false;
    windowCount = 0;
    timingHistory = 0;
    timingAlertActive = false;
  }

  float median(float* values) const {
    std::sort(values, values + count);
    return (values[(count - 1) / 2] + values[count / 2]) * 0.5f;
  }

  void finishBaseline() {
    strideCenter = median(strides);
    for (uint8_t i = 0; i < count; ++i) {
      strides[i] = std::fabs(strides[i] - strideCenter);
    }
    const float mad = median(strides);
    strideTolerance = std::max(120.0f, std::max(0.18f * strideCenter, 4.4478f * mad));
    savedImpactCenter = median(impacts);
    recomputeImpactThreshold();
  }

  void recomputeImpactThreshold() {
    const auto& config = settings();
    const float sensScale = sensitivityScale();
    impactThreshold = std::max({config.minHardLandingG * sensScale,
                                savedImpactCenter + (config.impactMarginG * sensScale),
                                (1.0f + (config.impactMultiplier - 1.0f) * sensScale) * savedImpactCenter});
  }

  Profile activeProfile;
  Sensitivity activeSensitivity = Sensitivity::Balanced;
  RollSample history[HistorySize] = {};
  uint8_t historyCount = 0;
  uint8_t historyNext = 0;
  RollWindow roll;
  uint32_t lastSampleMs = 0;
  uint32_t lastContactMs = 0;
  uint32_t timingContactMs = 0;
  uint32_t lastAirborneRollMs = 0;
  bool haveSample = false;
  bool haveContact = false;
  bool contactArmed = false;
  bool contactPending = false;
  bool contactClipped = false;
  uint8_t turnFrames = 0;
  bool haveTimingContact = false;
  bool timingAlertActive = false;
  bool rollEnabled = true;
  float peakImpact = 0;
  float peakVerticalImpact = 0;
  float shockEnergyG2Ms = 0;
  uint8_t highShockFrames = 0;
  float hybridRollAngle = 0.0f;
  float freeRollPeakDps = 0.0f;
  uint8_t fastRollSamples = 0;
  float strides[MaxBaselineIntervals] = {};
  float impacts[MaxBaselineIntervals] = {};
  uint8_t count = 0;
  uint8_t timingHistory = 0;
  uint8_t windowCount = 0;
  float strideCenter = 0;
  float strideTolerance = 0;
  float savedImpactCenter = 1.5f;
  float impactThreshold = 0;
};

}  // namespace GaitMonitor
