#pragma once
#include "DSP.hpp"
#include "RNNoise/rnnoise.h"
#include <Accelerate/Accelerate.h>
#include <array>
#include <memory>
#include <mutex>

namespace hearing {

// Sole writer is the main-run-loop event tap. Audio reads only recent host-clock
// times. A newer event may already be ahead of the buffer being rendered.
class InputTimes {
    std::array<std::atomic<uint64_t>, 16> times_{};
    unsigned next_ = 0;
public:
    void record(uint64_t time) noexcept { times_[next_++ % times_.size()].store(time, std::memory_order_relaxed); }
    void clear() noexcept { for (auto& t : times_) t.store(0, std::memory_order_relaxed); }
    bool near(uint64_t end) noexcept {
        for (auto& slot : times_) {
            auto time = slot.load(std::memory_order_relaxed);
            if (!time || end < time) continue;
            if (end-time <= 80000000) return true;
            slot.compare_exchange_strong(time,0,std::memory_order_relaxed);
        }
        return false;
    }
};

// Analyze the same 10 ms as the speech score. The noise-removal FFT has a
// longer window: at a beep edge it can still describe the previous sound.
class FrameSpectrum {
    static constexpr size_t bins = 256;
    std::array<float,480> window_{};
    std::array<float,512> windowed_{};
    std::array<float,bins> real_{}, imag_{}, noise_{}, power_{};
    FFTSetup fft_ = nullptr;
    bool initialized_ = false;
    size_t voiceBinsPerBand_ = 8;
    std::array<float,6> recentBandEnergy_{};
public:
    FrameSpectrum() = default;
    FrameSpectrum(const FrameSpectrum&) = delete;
    ~FrameSpectrum() { if (fft_) vDSP_destroy_fftsetup(fft_); }
    bool prepare(double inputRate) {
        // Stay inside the source passband after upsampling narrowband inputs.
        const double usableBins = .4*inputRate/(48000./512);
        voiceBinsPerBand_ = std::clamp<size_t>(size_t((usableBins-4)/6),1,8);
        if (!fft_) fft_ = vDSP_create_fftsetup(9,kFFTRadix2);
        for (size_t i=0; i<window_.size(); ++i)
            window_[i] = .5f-.5f*std::cos(2*M_PI*i/window_.size());
        initialized_ = false;
        recentBandEnergy_.fill(0);
        return fft_ != nullptr;
    }
    struct Reading { float toneHz, contrastDB; bool broadband; };
    Reading analyze(const std::array<float,480>& samples) noexcept {
        vDSP_vmul(samples.data(),1,window_.data(),1,windowed_.data(),1,480);
        DSPSplitComplex split{real_.data(),imag_.data()};
        vDSP_ctoz(reinterpret_cast<const DSPComplex*>(windowed_.data()),2,&split,1,bins);
        vDSP_fft_zrip(fft_,&split,1,9,FFT_FORWARD);
        vDSP_zvmags(&split,1,power_.data(),1,bins);
        float total = 0, strongestRatio = 1;
        size_t peak = 4;
        for (size_t k=2; k<bins-1; ++k) {
            total += power_[k];
            if (k>=4 && k<=96 && power_[k]>power_[peak]) peak=k;
        }
        // Three-bin energy limits random single-bin noise spikes. The floor
        // follows persistent background but cannot jump on the first impact.
        for (size_t k=1; k<bins; ++k) {
            const float value = std::max(1.f,power_[k]);
            if (!initialized_) noise_[k] = value;
            else noise_[k] += .02f*std::min(value-noise_[k],2*noise_[k]);
        }
        initialized_ = true;
        auto ratio = [&](size_t k) {
            return (power_[k-1]+power_[k]+power_[k+1])/(noise_[k-1]+noise_[k]+noise_[k+1]);
        };
        for (size_t k=3;k<=150;k+=3) strongestRatio=std::max(strongestRatio,ratio(k));
        const float narrow = power_[peak-1]+power_[peak]+power_[peak+1];
        const float tone = narrow > .72f*total && ratio(peak)>8 ? float(peak*48000./512) : 0;
        // Broadband noise can briefly score highly as speech at its onset.
        // Compare energy across six equal bands in the voice frequency range.
        std::array<float,6> bandEnergy{};
        for (size_t k=4; k<4+6*voiceBinsPerBand_; ++k) bandEnergy[(k-4)/voiceBinsPerBand_] += power_[k];
        float sum = 0;
        for (size_t b=0; b<bandEnergy.size(); ++b) {
            recentBandEnergy_[b] += .55f*(bandEnergy[b]-recentBandEnergy_[b]);
            sum += recentBandEnergy_[b];
        }
        const auto [low,high] = std::minmax_element(recentBandEnergy_.begin(),recentBandEnergy_.end());
        const bool broadband = *low > .025f*sum && *high < .43f*sum;
        return {tone,10*std::log10(strongestRatio),broadband};
    }
};

struct SoundFrame {
    float voice, prominence, levelDB, crestDB, toneHz, contrastDB = 60;
    bool broadband = false;
};

// All ages use 10 ms frames. Classify the sound before applying an optional
// veto: a timing hint can remove an opening/extension, never create one.
class ActivityDetector {
    int64_t frame_ = 0, lastPossible_ = -1000, lastValid_ = -1000, lastImpact_ = -1000, repeatUntil_ = -1000;
    int64_t priorToneEnd_ = -1000, lastSpeech_ = -1000;
    int toneFrames_ = 0, steadyToneFrames_ = 0, sustained_ = 0;
    bool steadyPulse_ = false;
    float tonePeakDB_ = -120;
    float lastTone_ = 0, priorPitch_ = 0, previousVoice_ = 0, previousLevel_ = -120;
    bool pending_ = false, pendingVeto_ = false;
    static bool sameTone(float a, float b) noexcept {
        return a > 0 && b > 0 && std::abs(a-b) <= std::max(100.f, .055f*b);
    }
public:
    bool confirmed() const noexcept { return lastValid_ == frame_; }
    bool advance(const SoundFrame& f, float threshold, float holdSeconds, bool inputNear) noexcept {
        ++frame_;
        // The FFT prominence and RNNoise score both have a tail. Require
        // energy in this frame too, particularly just after a beep or click.
        const bool fresh = f.contrastDB >= std::max(8.f,threshold-3);
        const bool above = fresh && f.prominence >= threshold;
        const bool sudden = f.levelDB > previousLevel_+10 && frame_-lastValid_ > 10;
        const bool impact = f.levelDB > -50 && (f.crestDB >= 13 || f.levelDB > previousLevel_+6.5f ||
            (f.crestDB >= 9 && f.levelDB > previousLevel_+2));
        if (impact && frame_-lastImpact_ >= 5) {
            if (frame_-lastImpact_ <= 85) repeatUntil_ = frame_ + 30;
            lastImpact_ = frame_;
        }
        const bool percussive = frame_-lastImpact_ <= 5;
        const bool tonal = f.toneHz > 0;
        if (!tonal || !sameTone(f.toneHz,lastTone_)) {
            if (steadyPulse_) { priorToneEnd_ = frame_-1; priorPitch_ = lastTone_; }
            toneFrames_ = steadyToneFrames_ = 0;
            tonePeakDB_ = -120; steadyPulse_ = false;
        }
        toneFrames_ = tonal ? std::min(20,toneFrames_+1) : 0;
        // A decaying key resonance may have a stable pitch too. Require a
        // sustained level within each of the two pulses before accepting it.
        tonePeakDB_ = std::max(tonePeakDB_,f.levelDB);
        steadyToneFrames_ = tonal && f.levelDB >= tonePeakDB_-8 ? std::min(5,steadyToneFrames_+1) : 0;
        steadyPulse_ |= steadyToneFrames_ >= 5;
        const bool repeatTone = steadyPulse_ && frame_-toneFrames_-priorToneEnd_ >= 2 &&
            frame_-priorToneEnd_ <= 80 && sameTone(f.toneHz,priorPitch_);
        lastTone_ = tonal ? f.toneHz : 0;
        const bool clearVoice = !f.broadband && fresh && f.prominence >= std::max(1.f,threshold-3) &&
            (f.voice > .51f || (f.voice > .30f && previousVoice_ > .30f));
        const bool possibleVoice = !f.broadband && above && f.voice > .10f && previousVoice_ > .10f;
        // A train of impacts must not accumulate into a sustained environmental sound.
        const bool prominentEnvironment = above || (f.broadband && f.contrastDB >= threshold);
        sustained_ = prominentEnvironment && !tonal && frame_ > repeatUntil_ && !impact ?
            std::min(20,sustained_+1) : 0;
        if (pending_ && fresh && !tonal && f.levelDB >= previousLevel_-12 && !pendingVeto_ && !inputNear)
            lastPossible_ = frame_-1;
        pending_ = !tonal && !clearVoice && possibleVoice && percussive;
        pendingVeto_ = inputNear;
        if (possibleVoice && !tonal && !percussive) lastPossible_ = frame_;
        const auto holdFrames = std::lround(holdSeconds*100);
        // Once voice is established, a quieter syllable can renew the hold.
        // Timing vetoes never participate in the speech classifier's history.
        const bool continuingVoice = frame_-lastSpeech_ < holdFrames && !percussive && !f.broadband &&
            f.voice > .22f && f.contrastDB >= 8 && f.prominence >= std::max(3.f,threshold-6);
        if (!tonal && ((clearVoice && !sudden) || continuingVoice)) {
            lastSpeech_ = lastValid_ = frame_;
        } else if ((tonal && f.contrastDB >= threshold && (toneFrames_ >= 20 || repeatTone)) ||
                   sustained_ >= 20) {
            lastValid_ = frame_;
        }
        previousVoice_ = f.voice;
        previousLevel_ = f.levelDB;
        // Weak evidence previews a syllable. Only a confirmed sound earns the full hold.
        return frame_-lastPossible_ < 10 || frame_-lastValid_ < holdFrames;
    }
};

// The ordinary detector alone earns a reopening window. Its history never
// includes relaxed evidence. Both detectors share the already analyzed frame.
class ActivityGate {
    static constexpr int windowFrames = 200; // 2 seconds at 10 ms/frame
    ActivityDetector ordinary_, followup_;
    int remaining_ = 0;
    bool earned_ = false, following_ = false;
public:
    bool advance(const SoundFrame& frame, float threshold, float hold, bool inputNear) noexcept {
        const bool open = ordinary_.advance(frame,threshold,hold,inputNear);
        if (ordinary_.confirmed()) {
            earned_ = true;
            remaining_ = 0;
            following_ = false;
        } else if (earned_ && !open) {
            earned_ = false;
            remaining_ = windowFrames;
            followup_ = ordinary_;
            return false;
        }
        if (remaining_ > 0 || following_) {
            const float margin = following_ ? 0.f : 3.f * remaining_ / windowFrames;
            if (remaining_ > 0) --remaining_;
            const bool active = followup_.advance(frame,std::max(3.f,threshold-margin),hold,inputNear);
            // A preview alone cannot reopen. A confirmed follow-up continues
            // at the ordinary threshold while the original deadline keeps aging.
            following_ = following_ ? active : followup_.confirmed();
        }
        return open || following_;
    }
};

// Native-rate samples go directly to playback. Only the classifier averages /
// interpolates to the 480 samples expected by RNNoise v0.1.1.
class SoundActivity {
    std::unique_ptr<DenoiseState,decltype(&rnnoise_destroy)> model_{nullptr,rnnoise_destroy};
    std::array<float,480> frame_{}, discard_{};
    size_t count_ = 0;
    double rate_ = 48000, phase_ = 0, area_ = 0, wetEnergy_ = 0;
    float previous_ = 0, prominence_ = 0;
    unsigned nativeSamples_ = 0;
    bool passing_ = false, detecting_ = false;
    FrameSpectrum spectrum_;
    ActivityGate decision_;
    Gate gate_;

    template<class Complete> void resample(float x, Complete completeFrame) noexcept {
        auto append = [&](float sample) {
            frame_[count_++] = sample * 32768.f;
            if (count_ == frame_.size()) { completeFrame(); count_ = 0; }
        };
        if (rate_ == 48000) { append(x); return; }
        if (rate_ > 48000) {
            // Fractional box integration before decimation.
            const double weight = 48000/rate_;
            const double used = std::min(1-phase_,weight);
            area_ += used*x; phase_ += used;
            if (phase_ >= 1) {
                append(float(area_));
                phase_ = weight-used; area_ = phase_*x;
            }
        } else {
            phase_ += 48000;
            while (phase_ >= rate_) {
                phase_ -= rate_;
                // Rates need not divide 48 kHz. Preserve samples after a frame
                // boundary until the next native sample has been consumed.
                const float interpolated = x + (previous_-x)*float(phase_/48000);
                append(interpolated);
            }
            previous_ = x;
        }
    }
public:
    bool prepare(double rate) {
        rate_ = rate; phase_ = area_ = wetEnergy_ = 0;
        nativeSamples_ = 0; count_ = 0; previous_ = prominence_ = 0; passing_ = detecting_ = false;
        decision_ = {}; gate_.prepare(rate);
        model_.reset(rnnoise_create(nullptr));
        if (!model_ || !spectrum_.prepare(rate)) return false;
        // The upstream model lazily allocates one shared FFT plan. Initialize it
        // exactly once, outside any audio callback and before parallel engines run.
        static std::once_flag warmup;
        std::call_once(warmup,[this] {
            frame_.fill(0); rnnoise_process_frame(model_.get(),discard_.data(),frame_.data());
        });
        return true;
    }
    void stop() { model_.reset(); }
    float envelope() const noexcept { return gate_.envelope(); }
    float process(float raw, float wet, float score, bool ready, float threshold,
                  float gain, float hold, InputTimes* inputs, uint64_t time,
                  bool automatic = true, bool manual = false) noexcept {
        const bool detect = automatic && ready;
        if (!detect && detecting_) { decision_ = {}; passing_ = false; }
        detecting_ = detect;
        const float y = gate_.process(wet,manual || (detect && passing_));
        wetEnergy_ += double(wet)*wet;
        ++nativeSamples_; prominence_ = std::max(prominence_,score);
        resample(std::clamp(raw,-1.f,1.f), [&] {
            if (automatic) {
                double energy = 0; float peak = 0;
                for (float value: frame_) { energy += double(value)*value; peak = std::max(peak,std::abs(value)); }
                const float rms = float(std::sqrt(energy/frame_.size()));
                const float level = 20*std::log10(std::max(1e-6f,rms/32768));
                const float crest = 20*std::log10(std::max(1.f, peak/std::max(.01f,rms)));
                const float p = rnnoise_process_frame(model_.get(),discard_.data(),frame_.data());
                const auto spectrum = spectrum_.analyze(frame_);
                if (detect) passing_ = decision_.advance({p,prominence_,level,crest,spectrum.toneHz,spectrum.contrastDB,spectrum.broadband},threshold,hold,
                                                         inputs && inputs->near(time));
            }
            gate_.updateGain(gain,10*std::log10(std::max(1e-12,wetEnergy_/nativeSamples_)));
            wetEnergy_ = 0; nativeSamples_ = 0; prominence_ = 0;
        });
        return y;
    }
};
}
