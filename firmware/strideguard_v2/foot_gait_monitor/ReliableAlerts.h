#pragma once
#include <cmath>
#include <stdint.h>

namespace ReliableAlerts {
// Initial walking-demo values. Tune from measured shoe-mounted IMU data.
constexpr float ImpactTriggerG = 3.0f;
constexpr float ImpactReleaseG = 1.8f;
constexpr float RollTriggerDps = 180.0f;
constexpr float RollTriggerDeg = 15.0f;
constexpr float RollQuietDps = 45.0f;
constexpr uint32_t RollWindowMs = 150;
constexpr uint32_t QuietMs = 150;
constexpr uint32_t CooldownMs = 500;
constexpr uint32_t MaxGapMs = 50;

struct Result {
  bool hardLanding = false, suddenRoll = false;
  float impactG = 0, rollDps = 0, rollDeg = 0;
};

class Rearm {
 public:
  bool update(uint32_t now, bool trigger, bool quiet) {
    if (armed) {
      if (!trigger) return false;
      armed = false; firedAt = now; quietActive = false;
      return true;
    }
    if (!quiet) quietActive = false;
    else if (!quietActive) { quietActive = true; quietSince = now; }
    if (quietActive && now - quietSince >= QuietMs && now - firedAt >= CooldownMs) {
      armed = true; quietActive = false;
    }
    return false;
  }
  void interruptQuiet() { quietActive = false; }
 private:
  bool armed = true, quietActive = false;
  uint32_t firedAt = 0, quietSince = 0;
};

class Detector {
 public:
  void reset() { *this = Detector(); }
  // Drop incomplete rotation evidence, but do not re-arm a latched alarm.
  void interrupt() {
    haveTime = false; count = next = 0;
    impactLatch.interruptQuiet(); rollLatch.interruptQuiet();
  }
  Result observe(uint32_t now, float impactG, float rollDps, bool clipped = false,
                 bool rollEnabled = true) {
    Result result;
    if (clipped || !std::isfinite(impactG) || !std::isfinite(rollDps)) {
      interrupt(); return result;
    }
    uint32_t dt = haveTime ? now - lastTime : 0;
    if (haveTime && dt == 0) return result;
    if (dt > MaxGapMs) { interrupt(); dt = 0; }
    haveTime = true; lastTime = now;
    result.impactG = impactG;
    result.hardLanding = impactLatch.update(now, impactG >= ImpactTriggerG,
                                            impactG <= ImpactReleaseG);
    if (!rollEnabled) { count = next = 0; rollLatch.interruptQuiet(); return result; }
    // Sliding window of signed rotation. Opposite motion cancels instead of accumulating.
    if (dt) {
      samples[next] = {now, dt, rollDps};
      next = (next + 1) % Capacity;
      if (count < Capacity) ++count;
    }
    float angle = 0, positive = 0, negative = 0;
    for (uint8_t i = 0; i < count; ++i) {
      const Sample& s = samples[(next + Capacity - 1 - i) % Capacity];
      const uint32_t age = now - s.time;
      if (age >= RollWindowMs) break;
      const uint32_t remaining = RollWindowMs - age;
      const uint32_t used = s.dt < remaining ? s.dt : remaining;
      angle += s.rate * (used * 0.001f);
      if (s.rate > positive) positive = s.rate;
      if (-s.rate > negative) negative = -s.rate;
    }
    const float peak = angle >= 0 ? positive : negative;
    const bool trigger = std::fabs(angle) >= RollTriggerDeg && peak >= RollTriggerDps;
    const bool quiet = std::fabs(rollDps) <= RollQuietDps && std::fabs(angle) < 5.0f;
    result.suddenRoll = rollLatch.update(now, trigger, quiet);
    result.rollDps = peak; result.rollDeg = angle;
    return result;
  }
 private:
  static constexpr uint8_t Capacity = 32;
  struct Sample { uint32_t time, dt; float rate; };
  Sample samples[Capacity] = {};
  uint8_t count = 0, next = 0;
  bool haveTime = false;
  uint32_t lastTime = 0;
  Rearm impactLatch, rollLatch;
};
} // namespace ReliableAlerts
