#import <XCTest/XCTest.h>
#include "MediaDucking.hpp"
#include <chrono>
#include <condition_variable>
#include <deque>
#include <mutex>

namespace {
struct DuckCall {
    AudioDeviceID device;
    float level, ramp;
};
struct Output {
    std::mutex mutex;
    std::condition_variable changed;
    std::deque<DuckCall> calls;
    std::atomic<bool> failNextRelease{false};

    OSStatus apply(AudioDeviceID device, float level, float ramp) {
        std::lock_guard lock(mutex);
        calls.push_back({device, level, ramp});
        changed.notify_one();
        return level == 1 && failNextRelease.exchange(false) ? kAudioHardwareUnspecifiedError : noErr;
    }
    DuckCall next() {
        std::unique_lock lock(mutex);
        if (!changed.wait_for(lock, std::chrono::seconds(3), [&]{ return !calls.empty(); }))
            return {0, -1, -1};
        auto first = calls.front();
        calls.pop_front();
        return first;
    }
};
}

@interface MediaDuckingTests : XCTestCase
@end
@implementation MediaDuckingTests
- (void)testGateLiveEditsAndDeviceOwnership {
    Output output;
    hearing::MediaDucking media([&](auto device, auto level, auto ramp) { return output.apply(device, level, ramp); });
    media.setDevice(7);
    media.setPassing(true);
    media.setRetainedPercent(25);
    media.setDevice(8); // Starting a fresh route discards the previous gate.
    media.setOutputAllowed(true);
    media.setPassing(true);
    auto first = output.next();
    XCTAssertEqual(first.device, 8u);
    XCTAssertEqualWithAccuracy(first.level, .5f, .0001f);
    XCTAssertEqualWithAccuracy(first.ramp, .12f, .0001f);
    media.setPassing(true);
    media.setRetainedPercent(25);
    media.setRetainedPercent(.0001f);
    XCTAssertEqualWithAccuracy(output.next().level, .001f, .00001f);
    media.setRetainedPercent(0);
    XCTAssertEqual(output.next().level, 0.f);
    media.setPassing(false);
    auto released = output.next();
    XCTAssertEqual(released.level, 1.f);
    XCTAssertEqualWithAccuracy(released.ramp, .40f, .0001f);
    media.setPassing(true);
    XCTAssertEqual(output.next().level, 0.f);
    media.setRetainedPercent(100);
    XCTAssertEqual(output.next().level, 1.f);
    media.setRetainedPercent(16);
    XCTAssertEqualWithAccuracy(output.next().level, .4f, .0001f);
    media.setOutputAllowed(false);
    XCTAssertEqual(output.next().level, 1.f);
    media.setDevice(0); // Capture-only calibration and stopped routes never acquire a duck.
    media.setOutputAllowed(true);
    media.setPassing(true);
    media.setDevice(9);
    media.setPassing(true);
    XCTAssertEqual(output.next().device, 9u);
    media.setDevice(10);
    auto previous = output.next();
    XCTAssertEqual(previous.device, 9u);
    XCTAssertEqual(previous.level, 1.f);
}
- (void)testRetryReleasesOldDeviceAfterTransientFailure {
    Output output;
    hearing::MediaDucking media([&](auto device, auto level, auto ramp) { return output.apply(device, level, ramp); });
    media.setDevice(7);
    media.setOutputAllowed(true);
    media.setPassing(true);
    media.setRetainedPercent(0);
    XCTAssertEqual(output.next().level, 0.f);
    output.failNextRelease = true;
    media.setDevice(0);
    XCTAssertEqual(output.next().level, 1.f);
    const auto retried = output.next();
    XCTAssertEqual(retried.device, 7u);
    XCTAssertEqual(retried.level, 1.f);
}
@end
