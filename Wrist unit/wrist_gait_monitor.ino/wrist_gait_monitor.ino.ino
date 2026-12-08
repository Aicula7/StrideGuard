#include <Arduino.h>
#include <Wire.h>
#include <Adafruit_DRV2605.h>
#include <BLEDevice.h>
#include <BLE2902.h>
#include <freertos/FreeRTOS.h>
#include <freertos/queue.h>
#include <atomic>
#include "GaitEventProtocol.h"
#if defined(CONFIG_BLUEDROID_ENABLED)
#include <esp_gattc_api.h>
#endif

Adafruit_DRV2605 drv;
bool hapticReady=false;
uint8_t hapticPhase=0,hapticPhases=0,hapticPriority=0;
uint32_t phaseStartMs=0;
constexpr uint32_t PulseMs=110;
constexpr uint8_t DriveLevel=0x40;
BLEClient* client=nullptr;
BLEScan* scanner=nullptr;
BLERemoteCharacteristic* control=nullptr;
QueueHandle_t eventQueue=nullptr,rawQueue=nullptr;
std::atomic<bool> disconnected(false);
std::atomic<BLEAdvertisedDevice*> discovered(nullptr);
std::atomic<uint32_t> rawDrops(0),eventDrops(0),invalidPackets(0);
bool subscribed=false,showRaw=true,seenSession=false,seenAlert=false,seenRaw=false,seenBaseline=false;
bool sessionVerified=false;
constexpr uint32_t SessionTimeoutMs=6000;
uint32_t subscriptionStartedMs=0;
#if defined(CONFIG_BLUEDROID_ENABLED)
esp_bd_addr_t refreshAddress={};
bool refreshPending=false,refreshAttempted=false;
#endif
uint32_t bootSession=0,lastSequence=0,lastRawMs=0,lastPacketAt=0,lastSummaryMs=0,lastPhoneRawMs=0;
uint16_t lastState=0,lastStride=0,lastTolerance=0,lastImpact=0;
uint32_t previousGaps=0,previousBad=0,previousTxDrops=0;
GaitEvents::Packet lastStatusPacket{};
bool hasLastStatusPacket=false;

constexpr const char* PhoneServiceUuid="87654321-4321-4321-4321-BA0987654321";
constexpr const char* PhoneNotifyUuid="FEDCBAFE-4321-4321-4321-FEDCBAFEDCBA";
BLECharacteristic* phoneNotify=nullptr;
BLE2902* phoneCccd=nullptr;
std::atomic<bool> restartPhoneAdvertising(false);
std::atomic<bool> phoneConnected(false);
std::atomic<bool> requestFootStatus(false);
std::atomic<uint8_t> pendingPhoneCommand(0);
bool phoneNotifyReported=false;

class PhoneServerCallbacks : public BLEServerCallbacks {
  void onConnect(BLEServer*) override {
    phoneConnected.store(true);
    requestFootStatus.store(true);
  }
  void onDisconnect(BLEServer*) override {
    phoneConnected.store(false);
    restartPhoneAdvertising.store(true);
  }
};

class PhoneCharCallbacks : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic* c) override {
    phoneConnected.store(true);
    auto val=c->getValue();
    if (val.length()>0) {
      const uint8_t b=static_cast<uint8_t>(val[0]);
      if (b==0x01) {
        requestFootStatus.store(true);
      } else {
        pendingPhoneCommand.store(b);
      }
    } else {
      requestFootStatus.store(true);
    }
  }
};

void startPhoneService() {
  auto* phoneServer=BLEDevice::createServer();
  phoneServer->setCallbacks(new PhoneServerCallbacks());
  auto* service=phoneServer->createService(PhoneServiceUuid);
  phoneNotify=service->createCharacteristic(PhoneNotifyUuid,
      BLECharacteristic::PROPERTY_READ |
      BLECharacteristic::PROPERTY_NOTIFY |
      BLECharacteristic::PROPERTY_WRITE |
      BLECharacteristic::PROPERTY_WRITE_NR);
  phoneNotify->setCallbacks(new PhoneCharCallbacks());
  phoneCccd=new BLE2902();
  phoneNotify->addDescriptor(phoneCccd);
  service->start();
  auto* advertising=BLEDevice::getAdvertising();
  advertising->addServiceUUID(PhoneServiceUuid);
  advertising->setScanResponse(true);
  BLEDevice::startAdvertising();
  Serial.printf("# PHONE ADVERTISING service=%s notify=%s\n",PhoneServiceUuid,PhoneNotifyUuid);
}

void forwardToPhone(GaitEvents::Packet& packet) {
  if (!sessionVerified || !phoneNotify || !phoneConnected.load()) return;

  if (packet.kind==GaitEvents::Raw) {
    const uint32_t now=millis();
    if (now-lastPhoneRawMs<100) return;
    lastPhoneRawMs=now;
  }

  phoneNotify->setValue(reinterpret_cast<uint8_t*>(&packet),sizeof(packet));
  phoneNotify->notify();
  if (!phoneNotifyReported && packet.kind!=GaitEvents::Raw) {
    phoneNotifyReported=true;
    Serial.printf("# PHONE NOTIFY_REQUESTED bytes=%u kind=%u\n",static_cast<unsigned>(sizeof(packet)),packet.kind);
  }
}

void stopPattern() {
  if (hapticReady) drv.setRealtimeValue(0);
  hapticPhase=hapticPhases=hapticPriority=0;
}
bool startPattern(uint8_t pulses) {
  if (!hapticReady || (hapticPhases && pulses<hapticPriority)) return false;
  stopPattern(); hapticPriority=pulses; hapticPhases=pulses*2-1;
  phaseStartMs=millis(); drv.setRealtimeValue(DriveLevel);
  return true;
}
void updatePattern() {
  if (!hapticPhases || millis()-phaseStartMs<PulseMs) return;
  if (++hapticPhase==hapticPhases) { stopPattern(); return; }
  phaseStartMs=millis(); drv.setRealtimeValue(hapticPhase%2==0 ? DriveLevel : 0);
}
void printHelp() {
  Serial.println("# HELP Protocol V2 | foot detector ~100 Hz | wireless raw trace ~50 Hz | baud=115200");
  Serial.println("# HELP PC commands: r=recalibrate; p=pause; g=resume; w=walking/reset; d=handheld/reset; 1/2/3=sensitivity");
  Serial.println("# HELP x/y/z=confirm SENSOR roll axis; n=disable roll; s=status; t=toggle raw; v=test motor; h=help");
  Serial.println("# COLUMNS DATA,foot_ms,ax_g,ay_g,az_g,gx_dps,gy_dps,gz_dps");
}
void receivePacket(BLERemoteCharacteristic*,uint8_t* data,size_t size,bool) {
  GaitEvents::Packet p;
  if (!GaitEvents::decode(data,size,p)) { invalidPackets.fetch_add(1); return; }
  if (p.kind==GaitEvents::Raw) {
    if (xQueueSend(rawQueue,&p,0)!=pdTRUE) rawDrops.fetch_add(1);
  } else if (xQueueSend(eventQueue,&p,0)!=pdTRUE) eventDrops.fetch_add(1);
}
class ClientCallbacks : public BLEClientCallbacks {
  void onConnect(BLEClient*) override {}
  void onDisconnect(BLEClient*) override { disconnected.store(true); }
};
class ScanCallbacks : public BLEAdvertisedDeviceCallbacks {
  void onResult(BLEAdvertisedDevice device) override {
    if (!device.haveServiceUUID() || !device.isAdvertisingService(BLEUUID(GaitEvents::ServiceUuid))) return;
    auto* target=new BLEAdvertisedDevice(device);
    BLEAdvertisedDevice* expected=nullptr;
    if (discovered.compare_exchange_strong(expected,target)) scanner->stop();
    else delete target;
  }
};
bool scheduleGattRefresh() {
#if defined(CONFIG_BLUEDROID_ENABLED)
  if (refreshAttempted) return false;
  auto address=client->getPeerAddress();
  memcpy(refreshAddress,address.getNative(),sizeof(refreshAddress));
  refreshAttempted=true;
  refreshPending=true;
  return true;
#else
  return false;
#endif
}

void connectFoot() {
  scanner->start(1,false);
  auto* target=discovered.exchange(nullptr);
  if (target && client->connect(target)) {
    client->getServices();
    auto* service=client->getService(BLEUUID(GaitEvents::ServiceUuid));
    auto* notify=service ? service->getCharacteristic(BLEUUID(GaitEvents::CharacteristicUuid)) : nullptr;
    auto* write=service ? service->getCharacteristic(BLEUUID(GaitEvents::ControlUuid)) : nullptr;
    const bool notifyReady=notify && notify->canNotify();
    const bool writeReady=write && write->canWrite();
    Serial.printf("# LINK GATT_CHECK service=%s data=%s control=%s\n",
        service?"FOUND":"MISSING",notifyReady?"READY":notify?"NO_NOTIFY":"MISSING",
        writeReady?"READY":write?"NOT_WRITABLE":"MISSING");
    const bool retryDiscovery=(!notifyReady || !writeReady) && scheduleGattRefresh();
    if (notifyReady && !retryDiscovery && !disconnected.load()) {
      control=writeReady ? write : nullptr;
      xQueueReset(rawQueue); xQueueReset(eventQueue);
      seenRaw=false; sessionVerified=false;
      notify->registerForNotify(receivePacket);
      subscribed=true;
      subscriptionStartedMs=lastPacketAt=millis();
      Serial.println("# LINK WAITING_FOR_V2_DATA");
    } else {
      control=nullptr;
      if (retryDiscovery) Serial.println("# LINK RETRYING_AFTER_GATT_REFRESH");
      else Serial.println("# LINK DATA_CHARACTERISTIC_UNAVAILABLE");
      if (client->isConnected()) client->disconnect();
    }
  }
  delete target; scanner->clearResults();
}
void observeSession(uint32_t session) {
  if (!sessionVerified) {
    Serial.printf("# LINK FOOT_CONNECTED protocol=V2 control=%s | wait for acquisition=RUNNING\n",
        control?"READY":"USB_ONLY");
#if defined(CONFIG_BLUEDROID_ENABLED)
    if (control) refreshAttempted=false;
#endif
  }
  sessionVerified=true;
  if (!seenSession || bootSession!=session) {
    seenSession=true; bootSession=session; seenAlert=false; seenRaw=false; seenBaseline=false;
    previousGaps=previousBad=previousTxDrops=0;
    Serial.printf("# SESSION foot_boot=%lu | NEW_FOOT_BOOT baseline/settings reset to configured defaults\n",
        static_cast<unsigned long>(session));
  }
}
void printState(uint16_t state,uint32_t time) {
  lastState=state;
  Serial.printf("# STATUS foot_ms=%lu mode=%s acquisition=%s baseline=%s roll_axis=%c roll_detection=%s\n",
      static_cast<unsigned long>(time),state&GaitEvents::Handheld ? "HANDHELD" : "WALKING",
      state&GaitEvents::Waiting ? "WAITING_SETTLE" : state&GaitEvents::Running ? "RUNNING" : "PAUSED",
      state&GaitEvents::Ready ? "READY" : "CALIBRATING",GaitEvents::axis(state),
      state&GaitEvents::AxisConfirmed ? "ENABLED" : "DISABLED_AXIS_UNCONFIRMED");
}
void processPacket(const GaitEvents::Packet& p) {
  lastPacketAt=millis();
  switch(p.kind) {
    case GaitEvents::Raw: {
      if (!sessionVerified) break;
      if (seenRaw) {
        const uint32_t dt=p.timestampMs-lastRawMs;
        if (dt>35 && dt<0x80000000u) Serial.printf("# QUALITY RAW_STREAM_GAP foot_ms=%lu gap_ms=%lu expected_about_ms=20\n",
            static_cast<unsigned long>(p.timestampMs),static_cast<unsigned long>(dt));
      }
      seenRaw=true; lastRawMs=p.timestampMs;
      if (showRaw) {
        const auto& r=p.data.raw;
        Serial.printf("DATA,%lu,%.3f,%.3f,%.3f,%.1f,%.1f,%.1f\n",static_cast<unsigned long>(p.timestampMs),
            r.ax/1000.0f,r.ay/1000.0f,r.az/1000.0f,r.gx/10.0f,r.gy/10.0f,r.gz/10.0f);
      }
      break;
    }
    case GaitEvents::Status: {
      lastStatusPacket=p;
      hasLastStatusPacket=true;
      const auto& s=p.data.status;
      observeSession(s.bootSession); printState(s.state,p.timestampMs);
      if (s.sampleGaps!=previousGaps || s.badSamples!=previousBad || s.txDrops!=previousTxDrops) {
        previousGaps=s.sampleGaps; previousBad=s.badSamples; previousTxDrops=s.txDrops;
      }
      break;
    }
    case GaitEvents::Baseline: {
      const auto& b=p.data.baseline;
      observeSession(b.bootSession);
      if (!seenBaseline || b.strideMs!=lastStride || b.toleranceMs!=lastTolerance || b.impactCentiG!=lastImpact) {
        seenBaseline=true; lastStride=b.strideMs; lastTolerance=b.toleranceMs; lastImpact=b.impactCentiG;
        Serial.printf("# BASELINE READY foot_ms=%lu stride_center_ms=%u timing_tolerance_ms=%u hard_landing_threshold_g=%.2f\n",
            static_cast<unsigned long>(p.timestampMs),b.strideMs,b.toleranceMs,b.impactCentiG/100.0f);
      }
      break;
    }
    case GaitEvents::Contact: {
      if (!sessionVerified) break;
      const auto& c=p.data.contact; const auto f=c.flags;
      const char* classification=f&GaitEvents::Clipped ? "SENSOR_CLIPPED_REVIEW_REQUIRED" :
          f&GaitEvents::RollAlert ? "SUSPECTED_SUDDEN_ROLL" :
          f&GaitEvents::ImpactAlert ? "HARD_LANDING" :
          f&GaitEvents::TimingAlert ? "TIMING_DEVIATION_TRIGGERED" :
          !(f&GaitEvents::Calibrated) ? "CALIBRATING" :
          !(f&GaitEvents::ValidInterval) ? "INTERVAL_UNAVAILABLE_OR_REJECTED" : "WITHIN_BASELINE";
      Serial.printf("# CONTACT foot_ms=%lu type=%s stride_ms=%u peak_g=%.2f roll_peak_dps=%u roll_angle_deg=%.1f baseline=%u/%u\n",
          static_cast<unsigned long>(p.timestampMs),classification,c.strideMs,
          c.peakCentiG/100.0f,c.rollDps,c.rollDeciDeg/10.0f,c.baselineCount,
          lastState&GaitEvents::Handheld ? 8u : 20u);
      break;
    }
    case GaitEvents::Timing: case GaitEvents::HardLanding: case GaitEvents::SuddenRoll: {
      const auto& a=p.data.alert; observeSession(a.bootSession);
      if (seenAlert) {
        uint32_t advance=a.sequence-lastSequence;
        if (!advance || advance>=0x80000000u) return;
      }
      seenAlert=true; lastSequence=a.sequence;
      if (p.kind==GaitEvents::Timing) {
        startPattern(1);
        Serial.printf("# ALERT type=TIMING_DEVIATION foot_ms=%lu stride_ms=%u baseline_ms=%d\n",
            static_cast<unsigned long>(p.timestampMs),a.primary,a.secondary);
      } else if (p.kind==GaitEvents::HardLanding) {
        startPattern(2);
        Serial.printf("# ALERT type=HARD_LANDING foot_ms=%lu impact_peak_g=%.2f threshold_g=%.2f\n",
            static_cast<unsigned long>(p.timestampMs),a.primary/100.0f,a.secondary/100.0f);
      } else {
        startPattern(3);
        Serial.printf("# ALERT type=SUSPECTED_SUDDEN_ROLL foot_ms=%lu roll_peak_dps=%u signed_angle_deg=%.1f\n",
            static_cast<unsigned long>(p.timestampMs),a.primary,a.secondary/10.0f);
      }
      break;
    }
    case GaitEvents::Ack: {
      const auto& a=p.data.ack; observeSession(a.bootSession);
      if (a.accepted && (a.command=='r'||a.command=='w'||a.command=='d'||a.command=='n')) {
        seenBaseline=false; lastStride=lastTolerance=lastImpact=0;
      }
      Serial.printf("# CONTROL ACK command=%c accepted=%u baseline=%u/%u\n",
          a.command,a.accepted,a.baselineCount,a.baselineTarget);
      printState(a.state,p.timestampMs);
      break;
    }
  }
}
void handlePcCommand(char c) {
  if (c=='\r'||c=='\n'||c==' ') return;
  if (c=='h') { printHelp(); return; }
  if (c=='t') { showRaw=!showRaw; Serial.printf("# CONTROL RAW_PC_OUTPUT=%s\n",showRaw?"ON":"OFF"); return; }
  if (c=='v') {
    const bool started=startPattern(3);
    Serial.printf("# CONTROL MOTOR_TEST requested_pulses=3 motor_action=%s\n",started?"STARTED":"UNAVAILABLE");
    return;
  }
  if (!strchr("rpgwdxyzns123",c)) { Serial.println("# CONTROL UNKNOWN_COMMAND send h for help"); return; }
  if (!subscribed || !sessionVerified) {
    Serial.println("# CONTROL NOT_SENT reason=WAIT_FOR_VALID_FOOT_DATA"); return;
  }
  if (!control) {
    Serial.println("# CONTROL NOT_SENT reason=BLE_CONTROL_UNAVAILABLE"); return;
  }
  uint8_t value=static_cast<uint8_t>(c);
  control->writeValue(&value,1,true);
  Serial.printf("# CONTROL SENT command=%c\n",c);
}
void setup() {
  Serial.begin(115200);
  delay(1000);
  Wire.begin();
  hapticReady=drv.begin(&Wire);
  if (hapticReady) { drv.setMode(DRV2605_MODE_REALTIME); stopPattern(); }
  else Serial.println("# QUALITY HAPTIC_UNAVAILABLE");
  eventQueue=xQueueCreate(32,sizeof(GaitEvents::Packet));
  rawQueue=xQueueCreate(64,sizeof(GaitEvents::Packet));
  if (!eventQueue||!rawQueue) { Serial.println("# FATAL RX_QUEUE_FAILED"); for (;;) delay(1000); }
  BLEDevice::init("StrideGuard_Wrist_Gait_V2");
  client=BLEDevice::createClient(); client->setClientCallbacks(new ClientCallbacks());
  scanner=BLEDevice::getScan();
  scanner->setAdvertisedDeviceCallbacks(new ScanCallbacks());
  scanner->setActiveScan(true);
  startPhoneService();
  printHelp(); Serial.println("# LINK WRIST_READY build=V2_PHONE_BRIDGE searching for V2 foot");
}
void loop() {
  if (restartPhoneAdvertising.exchange(false)) {
    phoneNotifyReported=false;
    BLEDevice::startAdvertising();
    Serial.println("# PHONE ADVERTISING restarted");
  }
  if (requestFootStatus.exchange(false)) {
    if (eventQueue) xQueueReset(eventQueue);
    if (rawQueue) xQueueReset(rawQueue);
    if (sessionVerified && hasLastStatusPacket) {
      forwardToPhone(lastStatusPacket);
    }
    if (control && subscribed) {
      uint8_t cmd='s';
      control->writeValue(&cmd,1,false);
    }
  }
  const uint8_t phoneCmd=pendingPhoneCommand.exchange(0);
  if (phoneCmd!=0) {
    const char c=static_cast<char>(phoneCmd);
    if (c=='v') {
      startPattern(3);
      Serial.println("# PHONE MOTOR_TEST -> 3 pulses triggered");
    } else if (strchr("rpgwdxyzns123",c) && control && subscribed) {
      uint8_t val=phoneCmd;
      control->writeValue(&val,1,false);
      Serial.printf("# PHONE FORWARDED_CMD command=%c\n",c);
    }
  }
  if (disconnected.exchange(false)) {
    subscribed=false; control=nullptr; xQueueReset(eventQueue); xQueueReset(rawQueue); stopPattern();
    seenRaw=false; sessionVerified=false; hasLastStatusPacket=false;
#if defined(CONFIG_BLUEDROID_ENABLED)
    if (refreshPending) {
      refreshPending=false;
      esp_ble_gattc_cache_refresh(refreshAddress);
    }
#endif
    Serial.println("# LINK FOOT_DISCONNECTED | no live data; reconnecting automatically");
  }
  while (Serial.available()) handlePcCommand(static_cast<char>(Serial.read()));
  updatePattern();
  if (!subscribed) {
    if (!hapticPhases) connectFoot();
    delay(1); return;
  }
  GaitEvents::Packet p;
  for (int i=0;i<8 && xQueueReceive(eventQueue,&p,0)==pdTRUE;++i) {
    processPacket(p);
    forwardToPhone(p);
  }
  for (int i=0;i<4 && xQueueReceive(rawQueue,&p,0)==pdTRUE;++i) {
    processPacket(p);
    forwardToPhone(p);
  }
  if (!sessionVerified && millis()-subscriptionStartedMs>=SessionTimeoutMs) {
    Serial.println("# LINK NO_VALID_V2_SESSION");
    scheduleGattRefresh();
    if (client->isConnected()) client->disconnect();
    return;
  }
  if (millis()-lastSummaryMs>=2000) {
    lastSummaryMs=millis();
    if (millis()-lastPacketAt>3000) Serial.println("# QUALITY NO_FOOT_DATA_OVER_3_SECONDS");
  }
  delay(1);
}
