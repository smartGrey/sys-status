#pragma once
#include <CoreAudio/CoreAudio.h>
#include <atomic>
#include <functional>
#include <memory>

namespace hearing {
class MediaDucking {
public:
    using Duck = std::function<OSStatus(AudioDeviceID, Float32, Float32)>;
    MediaDucking();
    explicit MediaDucking(Duck duck);
    ~MediaDucking();

    // Called by the engine lifecycle, with audio callbacks stopped.
    void setDevice(AudioDeviceID device);
    void setRetainedPercent(float percent);
    void setPassing(bool passing) noexcept;
    void setOutputAllowed(bool allowed) noexcept;
    bool outputAllowed() const noexcept { return allowed_.load(); }
    OSStatus error() const noexcept { return error_.load(); }

private:
    struct Control;
    std::shared_ptr<Control> control_;
    std::atomic<bool> allowed_{false}, passing_{false};
    std::atomic<float> retained_{100};
    std::atomic<OSStatus> error_{noErr};
};
}
