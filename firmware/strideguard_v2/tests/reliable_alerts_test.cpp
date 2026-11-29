#include <cassert>
#include <iostream>
#include "../foot_gait_monitor/ReliableAlerts.h"
int main() {
  ReliableAlerts::Detector d;
  uint32_t now = 0; int impacts = 0, rolls = 0;
  auto sample = [&](float g, float rate, bool clipped = false, bool enabled = true) {
    now += 10;
    auto r = d.observe(now, g, rate, clipped, enabled);
    impacts += r.hardLanding; rolls += r.suddenRoll;
  };
  auto normal = [&](int frames) { for (int i=0;i<frames;++i) sample(i%40==0?2.0f:1.0f, i%2?30.0f:-30.0f); };
  normal(6000); assert(impacts==0 && rolls==0);
  sample(3.6f,0); assert(impacts==1 && rolls==0);
  for(int i=0;i<100;++i) { sample(3.6f,0); } assert(impacts==1);
  normal(100); sample(3.4f,0); assert(impacts==2);
  normal(100); for(int i=0;i<8;++i) sample(1.0f,250); assert(rolls==1);
  for(int i=0;i<20;++i) { sample(1.0f,250); } assert(rolls==1);
  normal(100); for(int i=0;i<8;++i) sample(1.0f,-250); assert(rolls==2);
  normal(100); for(int i=0;i<8;++i) sample(1.0f,250,false,false); assert(rolls==2);
  normal(100); sample(8.0f,0,true); assert(impacts==2);
  // A gap must not turn a single held impact into a second event.
  sample(3.8f,0); assert(impacts==3); now+=100; sample(3.8f,0); assert(impacts==3);
  normal(100); sample(3.8f,0); for(int i=0;i<8;++i) sample(1.0f,250); assert(impacts==4 && rolls==3);
  std::cout << "PASS: normal walking, single impact, sustained event, repeat impact, positive/negative roll, axis disable, clipping, gap, independent alarms\n";
}
