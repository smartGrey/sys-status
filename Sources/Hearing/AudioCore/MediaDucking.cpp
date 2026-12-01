#include "MediaDucking.hpp"
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <algorithm>
#include <cmath>

namespace hearing {
struct MediaDucking::Control {
    Duck duck;
    dispatch_queue_t queue = dispatch_queue_create("com.smartgrey.netrate.hearing.ducking", DISPATCH_QUEUE_SERIAL);
    dispatch_source_t changes = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_OR, 0, 0, queue);
    dispatch_source_t retry = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_group_t cancelled = dispatch_group_create();
    // Only the serial queue reads or writes the device and applied level.
    MediaDucking *owner = nullptr;
    AudioDeviceID device = kAudioObjectUnknown, duckedDevice = kAudioObjectUnknown;
    float applied = 100;
    bool retryScheduled = false;

    explicit Control(Duck function) : duck(std::move(function)) {
        dispatch_source_set_event_handler(changes, ^{ update(); });
        dispatch_source_set_event_handler(retry, ^{
            retryScheduled = false;
            update();
        });
        const auto group = cancelled;
        for (auto source : {changes, retry}) {
            dispatch_group_enter(group);
            dispatch_source_set_cancel_handler(source, ^{ dispatch_group_leave(group); });
            dispatch_activate(source);
        }
    }
    ~Control() {
        dispatch_source_cancel(changes);
        dispatch_source_cancel(retry);
        dispatch_group_wait(cancelled, DISPATCH_TIME_FOREVER);
        dispatch_release(changes);
        dispatch_release(retry);
        dispatch_release(cancelled);
        dispatch_release(queue);
    }

    OSStatus apply(AudioDeviceID target, float percent) {
        if (duckedDevice && duckedDevice != target) {
            const OSStatus status = duck(duckedDevice, 1, .40f);
            if (status != noErr && status != kAudioHardwareBadDeviceError && status != kAudioHardwareBadObjectError)
                return status; // Keep ownership until released or the device disappears.
            duckedDevice = kAudioObjectUnknown;
            applied = 100;
        }
        if (!target || percent == applied) return noErr;
        if (!duck) return kAudioHardwareUnsupportedOperationError;
        // The HAL duck scalar has a square-law amplitude response on the tested system.
        const float scalar = std::sqrt(percent / 100.f);
        const OSStatus status = duck(target, scalar, .12f);
        if (status == noErr) {
            duckedDevice = target;
            applied = percent;
        }
        return status;
    }

    void update() {
        const float percent = owner ? owner->retained_.load() : 100;
        const bool active = owner && percent < 100 && owner->allowed_.load() && owner->passing_.load();
        const OSStatus status = apply(active ? device : kAudioObjectUnknown, percent);
        if (owner) owner->error_.store(status);
        const bool retryable = status != noErr && status != kAudioHardwareUnsupportedOperationError &&
            status != kAudioHardwareBadObjectError && status != kAudioHardwareBadDeviceError;
        if (retryable != retryScheduled) {
            retryScheduled = retryable;
            const auto when = retryable ? dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC) : DISPATCH_TIME_FOREVER;
            dispatch_source_set_timer(retry, when, DISPATCH_TIME_FOREVER, 50 * NSEC_PER_MSEC);
        }
    }
};

MediaDucking::MediaDucking() {
    // HAL tracks ducking per process. Release retries must outlive a disabled
    // module, and a retiring engine must never undo its successor's setting.
    static const auto systemControl = std::make_shared<Control>([](AudioDeviceID device, Float32 scalar, Float32 seconds) -> OSStatus {
        using DeviceDuck = OSStatus (*)(AudioDeviceID, Float32, const AudioTimeStamp *, Float32);
        static const auto duck = reinterpret_cast<DeviceDuck>(dlsym(RTLD_DEFAULT, "AudioDeviceDuck"));
        return duck ? duck(device, scalar, nullptr, seconds) : kAudioHardwareUnsupportedOperationError;
    });
    control_ = systemControl;
}

MediaDucking::MediaDucking(Duck duck) : control_(std::make_shared<Control>(std::move(duck))) {}

MediaDucking::~MediaDucking() {
    setDevice(kAudioObjectUnknown);
}

void MediaDucking::setDevice(AudioDeviceID device) {
    passing_.store(false);
    dispatch_sync(control_->queue, ^{
        if (!device && control_->owner != this) return;
        control_->owner = device ? this : nullptr;
        control_->device = device;
        error_.store(noErr);
        control_->update();
    });
}

void MediaDucking::setRetainedPercent(float percent) {
    percent = std::isfinite(percent) ? std::clamp(percent, 0.f, 100.f) : 100.f;
    if (retained_.exchange(percent) != percent) dispatch_source_merge_data(control_->changes, 1);
}

void MediaDucking::setOutputAllowed(bool allowed) noexcept {
    if (allowed_.exchange(allowed) != allowed && retained_.load() < 100)
        dispatch_source_merge_data(control_->changes, 1);
}

void MediaDucking::setPassing(bool passing) noexcept {
    // Single writer during capture. Wake the control queue only on gate edges.
    if (passing_.load() == passing) return;
    passing_.store(passing);
    if (retained_.load() < 100) dispatch_source_merge_data(control_->changes, 1);
}

}
