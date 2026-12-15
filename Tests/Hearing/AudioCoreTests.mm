#import <XCTest/XCTest.h>
#include "SoundActivity.hpp"
#include "HearingAudio.h"
#include <thread>
#include <limits>

@interface AudioCoreTests : XCTestCase
@end
@implementation AudioCoreTests
- (void)testSpeechThresholdAndHoldFromLastValidFrame {
    hearing::ActivityGate gate;
    hearing::SoundFrame voice{.9f, 15, -30, 5, 0};
    XCTAssertFalse(gate.advance(voice,19,.2f,false));
    voice.prominence = 16;
    XCTAssertTrue(gate.advance(voice,19,.2f,true));
    hearing::SoundFrame quiet{0,0,-65,4,0};
    for (int i=0;i<19;++i) XCTAssertTrue(gate.advance(quiet,19,.2f,true));
    XCTAssertFalse(gate.advance(quiet,19,.2f,true));
}
- (void)testSustainedEventsAndRepeatedTones {
    hearing::ActivityGate gate;
    hearing::SoundFrame tone{.8f,22,-26,4,1500}, quiet{0,0,-70,4,0};
    for(int i=0;i<8;++i) XCTAssertFalse(gate.advance(tone,19,.7f,false));
    for(int i=0;i<12;++i) XCTAssertFalse(gate.advance(quiet,19,.7f,false));
    for(int i=0;i<4;++i) XCTAssertFalse(gate.advance(tone,19,.7f,false));
    XCTAssertTrue(gate.advance(tone,19,.7f,false));
    for(float pitch : {0.f,1000.f}) {
        hearing::ActivityGate fresh;
        hearing::SoundFrame sound{0,22,-26,5,pitch};
        for(int i=0;i<19;++i) XCTAssertFalse(fresh.advance(sound,19,.7f,false));
        for(int i=0;i<3;++i) fresh.advance(sound,19,.7f,false);
        XCTAssertTrue(fresh.advance(sound,19,.7f,false));
    }
}
- (void)testDecayingKeyResonancesDoNotCountAsRepeatedBeeps {
    hearing::ActivityGate gate;
    for (int key=0; key<5; ++key) {
        for (int frame=0; frame<8; ++frame)
            XCTAssertFalse(gate.advance({0,24,-18.f-4*frame,5,1400},19,.7f,false));
        for (int frame=0; frame<5; ++frame)
            XCTAssertFalse(gate.advance({0,0,-60,4,0},19,.7f,false));
    }
}
- (void)testInputTimingCanOnlyRestrictAcousticOpenings {
    hearing::ActivityGate pure, assisted;
    hearing::SoundFrame ambiguous{.18f,22,-30,12,0};
    for(int i=0;i<3;++i) {
        bool opens=pure.advance(ambiguous,19,.2f,false);
        XCTAssertFalse(assisted.advance(ambiguous,19,.2f,true));
        if(i==2) XCTAssertTrue(opens);
    }
    uint32_t seed=7;
    for(int i=0;i<4000;++i) {
        seed=1664525*seed+1013904223;
        const hearing::SoundFrame f{float(seed%70)/100,float(seed%30),-float(20+seed%60),
                                    float(seed%16),seed%3 ? 0.f : 1500.f};
        const bool open=pure.advance(f,19,.2f,false);
        XCTAssertFalse(assisted.advance(f,19,.2f,(seed&2)!=0) && !open);
    }
    hearing::InputTimes times;
    times.record(100000000); times.record(170000000);
    XCTAssertTrue(times.near(160000000));
    XCTAssertFalse(times.near(99999999));
    XCTAssertFalse(times.near(251000000));
    times.clear();
    XCTAssertFalse(times.near(170000000));
}
- (void)testConfirmedSoundsCanReopenBrieflyAcrossSoundTypes {
    const hearing::SoundFrame origin{.8f,18,-34,4,0,18}, quiet{0,0,-63,4,0,0};
    const hearing::SoundFrame voice{.75f,11,-36,4,0,15}, tone{0,14,-36,4,1450,14};
    const hearing::SoundFrame noise{0,14,-36,5,0,14,true}, click{.05f,18,-32,17,0,16};
    // Base 15 dB. Each of these three events misses its ordinary opening criterion by 1 dB.
    for (const auto &weak : {voice,tone,noise}) {
        for (int gap : {75,205}) {
            hearing::ActivityGate gate;
            for (int i=0;i<30;++i) gate.advance(origin,15,.2f,false);
            for (int i=0;i<20+gap;++i) gate.advance(quiet,15,.2f,false);
            bool reopened = false;
            for (int i=0;i<35;++i) reopened |= gate.advance(weak,15,.2f,false);
            XCTAssertEqual(reopened,gap==75);
            // Even a weak voice that sustained an assisted opening cannot earn another window.
            for (int i=0;i<225;++i) gate.advance(quiet,15,.2f,false);
            for (int i=0;i<30;++i) XCTAssertFalse(gate.advance(weak,15,.2f,false));
        }
    }
    hearing::ActivityGate gate;
    for (int i=0;i<30;++i) gate.advance(origin,15,.2f,false);
    for (int i=0;i<25;++i) gate.advance(quiet,15,.2f,false);
    for (int i=0;i<160;++i) XCTAssertFalse(gate.advance(i%8==0 ? click : quiet,15,.2f,true));
}

- (void)testAssistedOpeningCannotRearmAndPreviewCannotEarnWindow {
    hearing::ActivityGate gate;
    const hearing::SoundFrame confirm{.8f,19,-35,5,0,18}, weak{0,13,-35,5,0,13,true};
    const hearing::SoundFrame quiet{0,0,-60,5,0,0}, preview{.17f,16,-36,4,0,16};
    auto frames = [&](hearing::SoundFrame frame,int count) {
        bool opened=false;
        for (int i=0;i<count;++i) opened |= gate.advance(frame,15,.2f,false);
        return opened;
    };
    XCTAssertTrue(frames(preview,6));
    frames(quiet,25);
    XCTAssertFalse(frames(weak,25));
    XCTAssertTrue(frames(confirm,25));
    frames(quiet,24);
    // Allow the existing repeated-impact veto and 20-frame confirmation to elapse.
    XCTAssertTrue(frames(weak,55));
    frames(quiet,30);
    XCTAssertFalse(frames(weak,55));
    XCTAssertTrue(frames(confirm,25));
    frames(quiet,24);
    XCTAssertTrue(frames(weak,55));
}

- (void)testMultipleQuietResponsesShareTheOriginalTwoSecondDeadline {
    hearing::ActivityGate gate;
    const hearing::SoundFrame strong{.8f,19,-35,5,0,18}, quiet{0,0,-60,4,0,0};
    const hearing::SoundFrame soft{.8f,11.5f,-38,4,0,14};
    auto frames = [&](hearing::SoundFrame frame,int count) {
        bool opened = false;
        for (int i=0;i<count;++i) opened |= gate.advance(frame,15,.2f,false);
        return opened;
    };
    XCTAssertTrue(frames(strong,30));
    frames(quiet,25);
    XCTAssertTrue(frames(soft,8));
    frames(quiet,65);
    XCTAssertTrue(frames(soft,8));
    // A second relaxed opening must not restart the original two-second clock.
    frames(quiet,118);
    XCTAssertFalse(frames(soft,8));
}

- (void)testManualPassOpensDuringLearningAndReleasesWithoutAutomaticHold {
    hearing::SoundActivity activity;
    XCTAssertTrue(activity.prepare(48000));
    auto process = [&](int samples,bool ready,bool automatic,bool held) {
        for(int i=0;i<samples;++i)
            activity.process(0,.1f,0,ready,15,0,3,nullptr,0,automatic,held);
        return activity.envelope();
    };
    XCTAssertEqual(process(960,false,true,false),0);
    XCTAssertEqualWithAccuracy(process(960,false,false,true),1,.001f);
    XCTAssertEqual(process(6000,false,false,false),0);
    XCTAssertEqualWithAccuracy(process(960,true,true,true),1,.001f);
    XCTAssertEqual(process(6000,true,true,false),0);
}

- (void)testEnvelopeChangesAreBounded {
    hearing::Gate gate; gate.prepare(48000);
    float previous=0;
    for (int i=0;i<30000;++i) {
        gate.process(i<1000 ? .1f : 0,i<1000);
        const float now=gate.envelope();
        XCTAssertLessThanOrEqual(std::abs(now-previous), 1.f/480 + .00001f);
        previous=now;
    }
}
- (void)testNonfiniteInputCannotPoisonMeter {
    hearing::Gate gate; gate.prepare(44100);
    XCTAssertTrue(std::isfinite(gate.process(std::numeric_limits<float>::quiet_NaN(),true)));
    XCTAssertTrue(std::isfinite(gate.process(std::numeric_limits<float>::infinity(),true)));
    XCTAssertTrue(std::isfinite(gate.envelope()));
    hearing::PeakLimiter limiter; limiter.prepare(48000);
    for (float value: {std::numeric_limits<float>::quiet_NaN(), std::numeric_limits<float>::infinity(),
                      -100.f,-1.f,-.2f,0.f,.2f,1.f,100.f})
        XCTAssertTrue(std::isfinite(limiter.process(value)));
}
- (void)testLimiterPassesQuietSignalWithFiveMillisecondDelay {
    for (double rate: {8000.,44100.,48000.,96000.,192000.}) {
        hearing::PeakLimiter limiter; limiter.prepare(rate);
        const auto delay=limiter.delayFrames();
        XCTAssertLessThanOrEqual(1000*delay/rate,5.13);
        std::vector<float> input(10000);
        for (size_t i=0;i<input.size();++i) {
            input[i]=.3f*std::sin(2*M_PI*500*i/rate);
            const float y=limiter.process(input[i]);
            XCTAssertEqualWithAccuracy(y,i<delay ? 0 : input[i-delay],1e-6);
        }
    }
}
- (void)testLimiterContainsTransientsAndRecoversWithoutOldAudio {
    hearing::PeakLimiter limiter; limiter.prepare(48000);
    uint32_t random=1;
    for (int i=0;i<192000;++i) {
        random=random*1664525+1013904223;
        const float x=i%17000==0 ? 100 : float(int32_t(random))/2147483648.f*(i%24000<12000 ? 8 : .1f);
        const float y=limiter.process(x);
        XCTAssertTrue(std::isfinite(y));
        XCTAssertLessThanOrEqual(std::abs(y),hearing::PeakLimiter::ceiling+1e-6f);
    }
    limiter.reset();
    for (int i=0;i<1000;++i) XCTAssertEqual(limiter.process(0),0);
    for (int i=0;i<48000;++i) limiter.process(.1);
    XCTAssertEqualWithAccuracy(limiter.process(.1),.1,1e-6);
}
- (void)testOverloadedSineRemainsClean {
    for (double rate: {44100.,48000.,96000.}) {
        hearing::PeakLimiter limiter; limiter.prepare(rate);
        const int count=int(rate/10);
        std::vector<float> output(count);
        for (int i=0;i<int(rate)+count;++i) {
            const float y=limiter.process(float(std::pow(10,4.0/20)*std::sin(2*M_PI*1000*i/rate)));
            if(i>=int(rate)) output[i-int(rate)]=y;
        }
        double fundamental=0,harmonics=0;
        for(int h=1;h<=20;++h) {
            double sine=0,cosine=0;
            for(int i=0;i<count;++i) {
                sine+=output[i]*std::sin(2*M_PI*1000*h*i/rate);
                cosine+=output[i]*std::cos(2*M_PI*1000*h*i/rate);
            }
            const double power=sine*sine+cosine*cosine;
            if(h==1) fundamental=power; else harmonics+=power;
        }
        const double thd=std::sqrt(harmonics/fundamental);
        NSLog(@"Limiter %.0f Hz: THD %.6f%%",rate,thd*100);
        XCTAssertLessThan(thd,.001);
        XCTAssertGreaterThan(std::sqrt(fundamental)*2/count,.69);
    }
}
- (void)testThirtySixDecibelGainAndSmoothChanges {
    hearing::Gate gate; gate.prepare(48000); gate.updateGain(36,-60);
    for(int i=0;i<48000;++i) gate.process(.001f,true);
    XCTAssertEqualWithAccuracy(gate.process(.001f,true),.0630957,.0001);
    hearing::PeakLimiter limiter; limiter.prepare(48000);
    for(int i=0;i<96000;++i) {
        if(i%4800==0) gate.updateGain(i%9600 ? 36.f : -12.f,-20);
        const float y=limiter.process(gate.process(.1f*std::sin(2*M_PI*1000*i/48000),true));
        XCTAssertTrue(std::isfinite(y));
        XCTAssertLessThanOrEqual(std::abs(y),hearing::PeakLimiter::ceiling+1e-6f);
    }
}
- (void)testCompressionPreservesUserAttenuationAndFavorsSoftSounds {
    auto steadyGain = [](float requested, float level) {
        hearing::Gate gate; gate.prepare(48000);
        float sample = 0;
        for (int i=0; i<48000; ++i) {
            if (i%480 == 0) gate.updateGain(requested,level);
            sample = gate.process(.01f,true);
        }
        return 20*std::log10(sample/.01f);
    };
    XCTAssertEqualWithAccuracy(steadyGain(28,-50),28,.05);
    XCTAssertEqualWithAccuracy(steadyGain(28,-16),18,.05);
    XCTAssertEqualWithAccuracy(steadyGain(-12,-16),-12,.05);
}

- (void)testSampleRateConversionPreservesFrequency {
    hearing::StreamBridge bridge; bridge.prepare(44100,48000,441,480);
    std::vector<float> input(441), output(480);
    uint64_t position=0, crossings=0; float previous=0;
    for (int block=0;block<400;++block) {
        for (auto &value: input) value=.1f*std::sin(2*M_PI*1000*position++/44100);
        bridge.push(input.data(),input.size()); bridge.render(output.data(),output.size());
        if (block>=100) {
            for (auto value: output) {
                if (previous<=0 && value>0) ++crossings;
                previous=value;
            }
        }
    }
    XCTAssertEqualWithAccuracy(double(crossings)/3,1000,3);
    XCTAssertEqual(bridge.underruns.load(),0u);
}
- (void)testFiveMinuteClockDriftRemainsBounded {
    for (bool clockAvailable: {true,false}) {
    for (double ppm: {-1000.0,1000.0}) {
        hearing::StreamBridge bridge; bridge.prepare(44100,48000,441,480);
        std::vector<float> input(441,.1f), output(480);
        double nextInput=0, nextOutput=0;
        const double inputPeriod=.01/(1+ppm/1e6);
        while (nextOutput<300) {
            if (nextInput<=nextOutput) {
                bridge.push(input.data(),input.size()); nextInput+=inputPeriod;
            } else {
                bridge.render(output.data(),output.size(),clockAvailable ? 1+ppm/1e6 : 1); nextOutput+=.01;
            }
        }
        XCTAssertLessThan(bridge.queueMS.load(),70);
        XCTAssertLessThanOrEqual(bridge.underruns.load(),2u);
        XCTAssertEqual(bridge.overflows.load(),0u);
    }
    }
}
- (void)testUnderflowAndOverflowRecoverWithoutOldBacklog {
    hearing::StreamBridge bridge; bridge.prepare(48000,48000,480,480);
    std::vector<float> large(48000,.1f), output(480);
    bridge.push(large.data(),large.size());
    XCTAssertGreaterThan(bridge.overflows.load(),0u);
    bridge.render(output.data(),output.size());
    XCTAssertLessThan(bridge.queueMS.load(),30);
    for (int i=0;i<20;++i) bridge.render(output.data(),output.size());
    XCTAssertGreaterThan(bridge.underruns.load(),0u);
    for (int i=0;i<10;++i) {
        bridge.push(large.data(),480); bridge.render(output.data(),480);
    }
    XCTAssertGreaterThan(output[300],.05f);
}
- (void)testConcurrentProducerConsumer {
    hearing::StreamBridge bridge; bridge.prepare(48000,48000,128,128);
    std::atomic<bool> complete{false}, finite{true};
    std::thread producer([&] {
        float input[128]; std::fill_n(input,128,.05f);
        for (int i=0;i<30000;++i) {
            bridge.push(input,128);
            if (i%32==0) std::this_thread::yield();
        }
        complete.store(true);
    });
    std::thread consumer([&] {
        float output[128];
        while (!complete.load()) {
            bridge.render(output,128);
            for (auto sample: output) if (!std::isfinite(sample)) finite.store(false);
        }
    });
    producer.join(); consumer.join();
    XCTAssertTrue(finite.load());
}
- (void)testEngineStartsMutedAndInvalidDevicesFailSafely {
    auto *engine=HearingCreate();
    XCTAssertNotEqual(HearingStart(engine,0,0),0);
    const auto snapshot=HearingReadSnapshot(engine);
    XCTAssertEqual(snapshot.running,0);
    HearingStop(engine); HearingStop(engine);
    HearingDestroy(engine);
}
@end
