// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Lock-free Apple CoreAudio RemoteIO sink (44100 Hz stereo S16) for DesmumeMetalCore:
//   - Race-free SPSC 64-bit monotonic ring buffer with deferred audio-thread flush
//   - Gentle Dynamic Rate Control (+/-0.5%) + 4-tap Catmull-Rom resampling (~46 ms target latency)
//   - Click-free 4 ms gain ramps, smooth underrun decay, and 128-frame high-water crossfade
//   - Independent user mute vs pause state, and clean Fast Forward batch decimation
//   - AVAudioSession interruption, route-change (AirPods/Bluetooth), and media-reset recovery

#import "core_audio_sink.h"

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <mutex>

namespace DesmumeMetal {

static constexpr uint32_t kRingFrames = 16384u;          // ~371.5 ms at 44100 Hz (power of 2)
static constexpr uint64_t kRingMask = kRingFrames - 1u;
static constexpr uint64_t kTargetFrames = 2048u;         // ~46.4 ms steady-state target fill
static constexpr uint64_t kPrimeFrames = 1100u;          // ~24.9 ms prefill on start / resume / flush
static constexpr uint64_t kRecoverFrames = 660u;         // ~15.0 ms prefill after unexpected underrun
static constexpr uint64_t kHighWaterFrames = 5120u;      // ~116.1 ms soft catch-up threshold
static constexpr uint64_t kFastForwardMaxFrames = 3072u; // ~69.7 ms cap during Fast Forward
static constexpr uint32_t kXfadeFrames = 128u;           // ~2.9 ms catch-up crossfade
static constexpr size_t kFfResumeRampFrames = 32u;       // ~0.7 ms fade-in after FF drop
static constexpr float kRampSamples = 176.0f;            // ~4.0 ms anti-pop mute/pause/volume ramp
static constexpr double kMaxDrcSkew = 0.005;             // +/-0.5% max rate adjustment (inaudible)
static constexpr double kDrcAlpha = 0.04;                // Smooth ~125 ms DRC error filter
static constexpr float kFfGainCap = 0.70f;               // Gentle Fast Forward volume ceiling
static constexpr float kUnderrunDecay = 0.94f;           // ~1.5 ms smooth decay to silence
static constexpr uint32_t kMicRingSize = 4096u;          // ~256 ms at 16 kHz mono (power of 2)
static constexpr uint64_t kMicRingMask = kMicRingSize - 1u;
static constexpr uint8_t kDsMicSilence = 0x40u;          // DS TSC2046 7-bit midpoint (0..127)
static constexpr double kDsMicTargetHz = 16000.0;

static inline float CatmullRom(float ym1, float y0, float y1, float y2, float t) {
    const float c0 = y0;
    const float c1 = 0.5f * (y1 - ym1);
    const float c2 = ym1 - 2.5f * y0 + 2.0f * y1 - 0.5f * y2;
    const float c3 = 0.5f * (y2 - ym1) + 1.5f * (y0 - y1);
    return ((c3 * t + c2) * t + c1) * t + c0;
}

static OSStatus RenderCallback(void* inRefCon,
                               AudioUnitRenderActionFlags* ioActionFlags,
                               const AudioTimeStamp* inTimeStamp,
                               UInt32 inBusNumber,
                               UInt32 inNumberFrames,
                               AudioBufferList* ioData);

struct CoreAudioSink::Impl {
    // Lifecycle state (NEVER touched from RenderCallback or PushStereoFrames)
    std::mutex lifecycleMutex;
    AudioComponentInstance unit = nullptr;
    id observer = nil;
    double sampleRate = 44100.0;
    bool running = false;
    bool unitStarted = false;
    bool interrupted = false;
    bool realMicRequested = false;
    bool realMicPermissionAsking = false;
    AVAudioEngine* micEngine = nil;

    // Lock-free SPSC microphone input ring (AVAudioEngine tap -> EmulationLoop ReadMicSample)
    alignas(64) uint8_t micRing[kMicRingSize] = {0};
    alignas(64) std::atomic<uint64_t> micReadPos{0};
    alignas(64) std::atomic<uint64_t> micWritePos{0};
    std::atomic<bool> realMicActive{false};
    float micDcFilter = 0.0f;
    double micDownsampleAcc = 0.0;

    // Lock-free SPSC ring buffer & control atomics
    alignas(64) int16_t ring[kRingFrames * 2u] = {0};
    alignas(64) std::atomic<uint64_t> readPos{0};
    alignas(64) std::atomic<uint64_t> writePos{0};
    std::atomic<uint64_t> flushTargetPos{0};
    std::atomic<uint32_t> flushSeq{0};
    std::atomic<bool> userMuted{false};
    std::atomic<bool> paused{false};
    std::atomic<bool> fastForward{false};
    std::atomic<float> volume{1.0f};

    // Producer-thread-only state
    bool ffDroppedLast = false;

    // Render-thread-only state (only reset in Stop() after AudioOutputUnitStop)
    uint32_t observedFlushSeq = 0;
    double fracPos = 0.0;
    double smoothedErr = 0.0;
    float prevL = 0.0f;
    float prevR = 0.0f;
    bool hasPrev = false;
    float lastOutL = 0.0f;
    float lastOutR = 0.0f;
    float gainEnv = 0.0f;
    bool primed = false;
    bool postUnderrun = false;
    uint32_t xfadePos = 0;
    uint32_t xfadeTotal = 0;
    int16_t xfadeBuf[kXfadeFrames * 2u] = {0};

    void RequestLockFreeFlush() {
        const uint64_t w = writePos.load(std::memory_order_acquire);
        flushTargetPos.store(w, std::memory_order_release);
        flushSeq.fetch_add(1u, std::memory_order_acq_rel);
    }

    void ResetRenderStateLocked(uint64_t newReadPos) {
        readPos.store(newReadPos, std::memory_order_release);
        observedFlushSeq = flushSeq.load(std::memory_order_acquire);
        fracPos = 0.0;
        smoothedErr = 0.0;
        prevL = prevR = 0.0f;
        hasPrev = false;
        lastOutL = lastOutR = 0.0f;
        gainEnv = 0.0f;
        primed = false;
        postUnderrun = false;
        xfadePos = 0;
        xfadeTotal = 0;
    }

    void ResetStoppedStateLocked() {
        writePos.store(0, std::memory_order_relaxed);
        flushTargetPos.store(0, std::memory_order_relaxed);
        flushSeq.store(0, std::memory_order_relaxed);
        ffDroppedLast = false;
        ResetRenderStateLocked(0);
    }

    bool HasMicUsageDescription() const {
        @autoreleasepool {
            id val = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"NSMicrophoneUsageDescription"];
            return [val isKindOfClass:[NSString class]] && [static_cast<NSString*>(val) length] > 0;
        }
    }

    bool IsMicCaptureWantedLocked() const {
        return running && !interrupted && realMicRequested &&
               !paused.load(std::memory_order_acquire) && HasMicUsageDescription();
    }

    bool ConfigureAudioSessionLocked() {
        @autoreleasepool {
            AVAudioSession* session = [AVAudioSession sharedInstance];
            const bool wantRecord =
                IsMicCaptureWantedLocked() &&
                ([AVAudioApplication sharedInstance].recordPermission == AVAudioApplicationRecordPermissionGranted);
            if (wantRecord) {
                [session setCategory:AVAudioSessionCategoryPlayAndRecord
                         withOptions:(AVAudioSessionCategoryOptionDefaultToSpeaker |
                                      AVAudioSessionCategoryOptionAllowBluetoothA2DP |
                                      AVAudioSessionCategoryOptionMixWithOthers)
                               error:nil];
            } else {
                [session setCategory:AVAudioSessionCategoryPlayback
                         withOptions:AVAudioSessionCategoryOptionMixWithOthers
                               error:nil];
            }
            [session setPreferredSampleRate:sampleRate error:nil];
            [session setPreferredIOBufferDuration:0.005 error:nil];
            NSError* actErr = nil;
            const BOOL ok = [session setActive:YES error:&actErr];
            return ok != NO;
        }
    }

    void StopMicEngineLocked() {
        realMicActive.store(false, std::memory_order_release);
        if (micEngine) {
            @autoreleasepool {
                AVAudioInputNode* input = micEngine.inputNode;
                if (input) {
                    [input removeTapOnBus:0];
                }
                [micEngine stop];
                micEngine = nil;
            }
        }
        micReadPos.store(0, std::memory_order_relaxed);
        micWritePos.store(0, std::memory_order_relaxed);
        micDcFilter = 0.0f;
        micDownsampleAcc = 0.0;
    }

    void SyncMicCaptureLocked(const std::shared_ptr<Impl>& selfKeep) {
        if (!IsMicCaptureWantedLocked()) {
            const bool wasActive = (micEngine != nil) || realMicActive.load(std::memory_order_relaxed);
            StopMicEngineLocked();
            if (wasActive && running && !interrupted) {
                ConfigureAudioSessionLocked();
            }
            return;
        }

        const AVAudioApplicationRecordPermission perm = [AVAudioApplication sharedInstance].recordPermission;
        if (perm == AVAudioApplicationRecordPermissionDenied) {
            StopMicEngineLocked();
            return;
        }
        if (perm == AVAudioApplicationRecordPermissionUndetermined) {
            if (!realMicPermissionAsking && selfKeep) {
                realMicPermissionAsking = true;
                std::weak_ptr<Impl> weakSelf = selfKeep;
                [AVAudioApplication requestRecordPermissionWithCompletionHandler:^(BOOL granted) {
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                        auto s = weakSelf.lock();
                        if (!s) return;
                        std::lock_guard<std::mutex> lk(s->lifecycleMutex);
                        s->realMicPermissionAsking = false;
                        if (granted) {
                            s->SyncMicCaptureLocked(s);
                        }
                    });
                }];
            }
            return;
        }

        if (micEngine && micEngine.isRunning) {
            realMicActive.store(true, std::memory_order_release);
            return;
        }

        StopMicEngineLocked();
        if (!ConfigureAudioSessionLocked()) {
            return;
        }

        @autoreleasepool {
            AVAudioEngine* engine = [[AVAudioEngine alloc] init];
            AVAudioInputNode* input = engine.inputNode;
            if (!input) return;
            AVAudioFormat* hwFmt = [input outputFormatForBus:0];
            if (!hwFmt || hwFmt.sampleRate < 8000.0 || hwFmt.channelCount < 1) {
                return;
            }
            const double inRate = hwFmt.sampleRate;
            const double step = std::max(1.0, inRate / kDsMicTargetHz);
            Impl* rawImpl = this;
            [input installTapOnBus:0
                        bufferSize:1024
                            format:hwFmt
                             block:^(AVAudioPCMBuffer* buffer, AVAudioTime* when) {
                (void)when;
                if (!rawImpl->realMicActive.load(std::memory_order_acquire)) return;
                if (!buffer || buffer.frameLength == 0 || !buffer.floatChannelData) return;
                const float* ch0 = buffer.floatChannelData[0];
                if (!ch0) return;
                const uint32_t count = buffer.frameLength;
                uint64_t w = rawImpl->micWritePos.load(std::memory_order_relaxed);
                double acc = rawImpl->micDownsampleAcc;
                float dc = rawImpl->micDcFilter;
                for (uint32_t i = 0; i < count; ++i) {
                    const float x = ch0[i];
                    dc = dc * 0.992f + x * 0.008f;
                    acc += 1.0;
                    if (acc >= step) {
                        acc -= step;
                        const float ac = std::clamp((x - dc) * 2.2f, -1.0f, 1.0f);
                        const int q = std::clamp(int(std::lround(ac * 63.0f + 64.0f)), 0, 127);
                        rawImpl->micRing[w & kMicRingMask] = uint8_t(q);
                        ++w;
                    }
                }
                rawImpl->micDownsampleAcc = acc;
                rawImpl->micDcFilter = dc;
                rawImpl->micWritePos.store(w, std::memory_order_release);
            }];
            realMicActive.store(true, std::memory_order_release);
            NSError* startErr = nil;
            if ([engine startAndReturnError:&startErr]) {
                micEngine = engine;
            } else {
                realMicActive.store(false, std::memory_order_release);
                [input removeTapOnBus:0];
            }
        }
    }

    void DisposeAudioUnitLocked() {
        if (!unit) {
            unitStarted = false;
            return;
        }
        if (unitStarted) {
            AudioOutputUnitStop(unit);
            unitStarted = false;
        }
        AudioUnitUninitialize(unit);
        AudioComponentInstanceDispose(unit);
        unit = nullptr;
    }

    bool CreateAndStartAudioUnitLocked() {
        DisposeAudioUnitLocked();
        ConfigureAudioSessionLocked();

        AudioComponentDescription desc{};
        desc.componentType = kAudioUnitType_Output;
        desc.componentSubType = kAudioUnitSubType_RemoteIO;
        desc.componentManufacturer = kAudioUnitManufacturer_Apple;

        AudioComponent comp = AudioComponentFindNext(nullptr, &desc);
        if (!comp) return false;
        if (AudioComponentInstanceNew(comp, &unit) != noErr || !unit) {
            unit = nullptr;
            return false;
        }

        UInt32 enable = 1;
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO,
                             kAudioUnitScope_Output, 0, &enable, sizeof(enable));

        AudioStreamBasicDescription fmt{};
        fmt.mSampleRate = sampleRate;
        fmt.mFormatID = kAudioFormatLinearPCM;
        fmt.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
        fmt.mFramesPerPacket = 1;
        fmt.mChannelsPerFrame = 2;
        fmt.mBitsPerChannel = 16;
        fmt.mBytesPerFrame = 4;
        fmt.mBytesPerPacket = 4;
        AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat,
                             kAudioUnitScope_Input, 0, &fmt, sizeof(fmt));

        AURenderCallbackStruct cb{};
        cb.inputProc = &RenderCallback;
        cb.inputProcRefCon = this;
        AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback,
                             kAudioUnitScope_Input, 0, &cb, sizeof(cb));

        if (AudioUnitInitialize(unit) != noErr) {
            AudioComponentInstanceDispose(unit);
            unit = nullptr;
            return false;
        }
        if (AudioOutputUnitStart(unit) != noErr) {
            AudioUnitUninitialize(unit);
            AudioComponentInstanceDispose(unit);
            unit = nullptr;
            return false;
        }
        unitStarted = true;
        return true;
    }

    void EnsureRunningIfActive(const std::shared_ptr<Impl>& selfKeep = nullptr) {
        std::lock_guard<std::mutex> lk(lifecycleMutex);
        if (!running || interrupted) return;
        if (!unit) {
            RequestLockFreeFlush();
            CreateAndStartAudioUnitLocked();
            SyncMicCaptureLocked(selfKeep);
            return;
        }
        UInt32 isRunning = 0;
        UInt32 sz = sizeof(isRunning);
        const OSStatus st = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_IsRunning,
                                                 kAudioUnitScope_Global, 0, &isRunning, &sz);
        if (st != noErr || !isRunning || !unitStarted) {
            ConfigureAudioSessionLocked();
            if (AudioOutputUnitStart(unit) == noErr) {
                unitStarted = true;
            }
        }
        SyncMicCaptureLocked(selfKeep);
    }

    void OnInterruption(bool began, const std::shared_ptr<Impl>& selfKeep) {
        std::lock_guard<std::mutex> lk(lifecycleMutex);
        if (!running) return;
        if (began) {
            interrupted = true;
            StopMicEngineLocked();
            if (unit && unitStarted) {
                AudioOutputUnitStop(unit);
                unitStarted = false;
            }
            return;
        }
        interrupted = false;
        RequestLockFreeFlush();
        if (!unit) {
            CreateAndStartAudioUnitLocked();
            SyncMicCaptureLocked(selfKeep);
            return;
        }
        ConfigureAudioSessionLocked();
        if (!unitStarted && AudioOutputUnitStart(unit) == noErr) {
            unitStarted = true;
        }
        SyncMicCaptureLocked(selfKeep);
    }

    void OnRouteChange(AVAudioSessionRouteChangeReason reason, const std::shared_ptr<Impl>& selfKeep) {
        switch (reason) {
            case AVAudioSessionRouteChangeReasonNewDeviceAvailable:
            case AVAudioSessionRouteChangeReasonOldDeviceUnavailable:
            case AVAudioSessionRouteChangeReasonCategoryChange:
            case AVAudioSessionRouteChangeReasonOverride:
            case AVAudioSessionRouteChangeReasonWakeFromSleep:
                {
                    std::lock_guard<std::mutex> lk(lifecycleMutex);
                    if (micEngine) {
                        StopMicEngineLocked();
                    }
                }
                EnsureRunningIfActive(selfKeep);
                break;
            default:
                break;
        }
    }

    void OnMediaServicesReset(const std::shared_ptr<Impl>& selfKeep) {
        std::lock_guard<std::mutex> lk(lifecycleMutex);
        if (!running) return;
        interrupted = false;
        StopMicEngineLocked();
        DisposeAudioUnitLocked();
        // AudioUnit is stopped so RenderCallback is not executing, while EmulationLoop
        // may still be running PushStereoFrames: keep writePos untouched and advance readPos.
        const uint64_t curW = writePos.load(std::memory_order_acquire);
        ResetRenderStateLocked(curW);
        CreateAndStartAudioUnitLocked();
        SyncMicCaptureLocked(selfKeep);
    }
};

static OSStatus RenderCallback(void* inRefCon,
                               AudioUnitRenderActionFlags*,
                               const AudioTimeStamp*,
                               UInt32,
                               UInt32 inNumberFrames,
                               AudioBufferList* ioData) {
    auto* impl = reinterpret_cast<CoreAudioSink::Impl*>(inRefCon);
    if (!impl || !ioData || ioData->mNumberBuffers < 1 || !ioData->mBuffers[0].mData) return noErr;

    int16_t* out = reinterpret_cast<int16_t*>(ioData->mBuffers[0].mData);
    const uint32_t maxBufFrames = ioData->mBuffers[0].mDataByteSize / (2u * sizeof(int16_t));
    const uint32_t frames = std::min(inNumberFrames, maxBufFrames);
    if (frames == 0) return noErr;

    uint64_t r = impl->readPos.load(std::memory_order_relaxed);
    const uint32_t curFlushSeq = impl->flushSeq.load(std::memory_order_acquire);
    uint64_t w = impl->writePos.load(std::memory_order_acquire);

    if (curFlushSeq != impl->observedFlushSeq) {
        impl->observedFlushSeq = curFlushSeq;
        const uint64_t target = impl->flushTargetPos.load(std::memory_order_acquire);
        w = impl->writePos.load(std::memory_order_acquire);
        if (target > r && target <= w) {
            r = target;
        }
        impl->fracPos = 0.0;
        impl->hasPrev = false;
        impl->primed = false;
        impl->postUnderrun = false;
        impl->xfadePos = 0;
        impl->xfadeTotal = 0;
        impl->smoothedErr = 0.0;
        impl->gainEnv = 0.0f;
    }

    const bool isPaused = impl->paused.load(std::memory_order_relaxed);
    const bool isMuted = impl->userMuted.load(std::memory_order_relaxed);
    const bool isFf = impl->fastForward.load(std::memory_order_relaxed);
    const float vol = impl->volume.load(std::memory_order_relaxed);
    const bool wantSilence = isPaused || isMuted || (vol <= 0.001f);
    const float targetGain = wantSilence ? 0.0f : (isFf ? std::min(vol, kFfGainCap) : vol);

    auto decayToSilence = [&](uint32_t startIdx) {
        if (std::fabs(impl->lastOutL) < 0.5f && std::fabs(impl->lastOutR) < 0.5f) {
            impl->lastOutL = 0.0f;
            impl->lastOutR = 0.0f;
            std::memset(out + startIdx * 2u, 0, size_t(frames - startIdx) * 2u * sizeof(int16_t));
            return;
        }
        for (uint32_t i = startIdx; i < frames; ++i) {
            impl->lastOutL *= kUnderrunDecay;
            impl->lastOutR *= kUnderrunDecay;
            if (std::fabs(impl->lastOutL) < 0.5f) impl->lastOutL = 0.0f;
            if (std::fabs(impl->lastOutR) < 0.5f) impl->lastOutR = 0.0f;
            out[i * 2u + 0u] = int16_t(impl->lastOutL);
            out[i * 2u + 1u] = int16_t(impl->lastOutR);
        }
    };

    // Fast path when already cleanly faded to silence.
    if (wantSilence && impl->gainEnv <= 0.0001f) {
        impl->gainEnv = 0.0f;
        decayToSilence(0);
        if (isPaused) {
            r = w;
            impl->primed = false;
            impl->postUnderrun = false;
            impl->hasPrev = false;
            impl->fracPos = 0.0;
            impl->smoothedErr = 0.0;
        } else if (w > r + kTargetFrames) {
            // Game is running muted: keep ring near target so unmuting resumes live without lag.
            r = w - kTargetFrames;
            impl->hasPrev = false;
            impl->fracPos = 0.0;
        }
        impl->xfadePos = 0;
        impl->xfadeTotal = 0;
        impl->readPos.store(r, std::memory_order_release);
        return noErr;
    }

    uint64_t avail = (w >= r) ? (w - r) : 0ull;

    // Wait for a small cushion after boot, unpause, flush, or underrun to prevent stutter bursts.
    if (!impl->primed) {
        if (!wantSilence) {
            const uint64_t needPrime = impl->postUnderrun ? kRecoverFrames : kPrimeFrames;
            if (avail >= needPrime) {
                impl->primed = true;
                impl->postUnderrun = false;
            }
        }
        if (!impl->primed) {
            impl->gainEnv = 0.0f;
            decayToSilence(0);
            impl->readPos.store(r, std::memory_order_release);
            return noErr;
        }
    }

    // Soft high-water catch-up: crossfade smoothly to target latency instead of letting lag grow.
    if (!wantSilence && avail > kHighWaterFrames && impl->xfadeTotal == 0) {
        for (uint32_t k = 0; k < kXfadeFrames; ++k) {
            const uint32_t srcIdx = uint32_t((r + k) & kRingMask) * 2u;
            impl->xfadeBuf[k * 2u + 0u] = impl->ring[srcIdx + 0u];
            impl->xfadeBuf[k * 2u + 1u] = impl->ring[srcIdx + 1u];
        }
        r = w - kTargetFrames;
        avail = kTargetFrames;
        impl->fracPos = 0.0;
        impl->hasPrev = false;
        impl->xfadePos = 0;
        impl->xfadeTotal = kXfadeFrames;
        impl->smoothedErr = 0.0;
    }

    // Smooth Dynamic Rate Control (+/-0.5% max) locks buffer occupancy near ~46 ms without pitch drift.
    const double rawErr =
        std::clamp((double(avail) - double(kTargetFrames)) / double(kTargetFrames), -1.0, 1.0);
    impl->smoothedErr += kDrcAlpha * (rawErr - impl->smoothedErr);
    const double rate =
        isFf ? 1.0
             : std::clamp(1.0 + kMaxDrcSkew * impl->smoothedErr, 1.0 - kMaxDrcSkew, 1.0 + kMaxDrcSkew);

    constexpr float kRampStep = 1.0f / kRampSamples;
    for (uint32_t i = 0; i < frames; ++i) {
        float g = impl->gainEnv;
        if (g < targetGain) {
            g = std::min(targetGain, g + kRampStep);
        } else if (g > targetGain) {
            g = std::max(targetGain, g - kRampStep);
        }
        impl->gainEnv = g;

        if (w - r < 3u) {
            decayToSilence(i);
            if (!wantSilence) {
                impl->primed = false;
                impl->postUnderrun = true;
                impl->gainEnv = 0.0f;
                impl->xfadePos = 0;
                impl->xfadeTotal = 0;
            } else {
                impl->gainEnv = 0.0f;
            }
            break;
        }

        const uint32_t idx0 = uint32_t(r & kRingMask) * 2u;
        const uint32_t idx1 = uint32_t((r + 1u) & kRingMask) * 2u;
        const uint32_t idx2 = uint32_t((r + 2u) & kRingMask) * 2u;

        const float y0L = float(impl->ring[idx0 + 0u]);
        const float y0R = float(impl->ring[idx0 + 1u]);
        const float ym1L = impl->hasPrev ? impl->prevL : y0L;
        const float ym1R = impl->hasPrev ? impl->prevR : y0R;
        const float y1L = float(impl->ring[idx1 + 0u]);
        const float y1R = float(impl->ring[idx1 + 1u]);
        const float y2L = float(impl->ring[idx2 + 0u]);
        const float y2R = float(impl->ring[idx2 + 1u]);

        const float t = float(impl->fracPos);
        float sL = CatmullRom(ym1L, y0L, y1L, y2L, t);
        float sR = CatmullRom(ym1R, y0R, y1R, y2R, t);

        if (impl->xfadePos < impl->xfadeTotal) {
            const float alpha = float(impl->xfadePos + 1u) / float(impl->xfadeTotal);
            const float oldL = float(impl->xfadeBuf[impl->xfadePos * 2u + 0u]);
            const float oldR = float(impl->xfadeBuf[impl->xfadePos * 2u + 1u]);
            sL = oldL + (sL - oldL) * alpha;
            sR = oldR + (sR - oldR) * alpha;
            impl->xfadePos++;
            if (impl->xfadePos >= impl->xfadeTotal) {
                impl->xfadePos = 0;
                impl->xfadeTotal = 0;
            }
        }

        const float outL = std::clamp(sL * g, -32768.0f, 32767.0f);
        const float outR = std::clamp(sR * g, -32768.0f, 32767.0f);
        impl->lastOutL = outL;
        impl->lastOutR = outR;
        out[i * 2u + 0u] = int16_t(outL);
        out[i * 2u + 1u] = int16_t(outR);

        const double nextFrac = impl->fracPos + rate;
        const uint64_t step = uint64_t(nextFrac);
        impl->fracPos = nextFrac - double(step);
        if (step > 0u) {
            const uint32_t prevIdx = uint32_t((r + step - 1u) & kRingMask) * 2u;
            impl->prevL = float(impl->ring[prevIdx + 0u]);
            impl->prevR = float(impl->ring[prevIdx + 1u]);
            impl->hasPrev = true;
            r += step;
        }
    }

    impl->readPos.store(r, std::memory_order_release);
    return noErr;
}

} // namespace DesmumeMetal

@interface RBDesmumeAudioSessionObserver : NSObject
- (instancetype)initWithImpl:(std::weak_ptr<DesmumeMetal::CoreAudioSink::Impl>)weakImpl;
@end

@implementation RBDesmumeAudioSessionObserver {
    std::weak_ptr<DesmumeMetal::CoreAudioSink::Impl> _weakImpl;
}

- (instancetype)initWithImpl:(std::weak_ptr<DesmumeMetal::CoreAudioSink::Impl>)weakImpl {
    self = [super init];
    if (self) {
        _weakImpl = std::move(weakImpl);
    }
    return self;
}

- (void)handleInterruption:(NSNotification*)note {
    auto impl = _weakImpl.lock();
    if (!impl) return;
    NSNumber* typeVal = note.userInfo[AVAudioSessionInterruptionTypeKey];
    if (!typeVal) return;
    const auto type = static_cast<AVAudioSessionInterruptionType>(typeVal.unsignedIntegerValue);
    if (type == AVAudioSessionInterruptionTypeBegan) {
        impl->OnInterruption(true, impl);
    } else if (type == AVAudioSessionInterruptionTypeEnded) {
        impl->OnInterruption(false, impl);
    }
}

- (void)handleRouteChange:(NSNotification*)note {
    auto impl = _weakImpl.lock();
    if (!impl) return;
    NSNumber* reasonVal = note.userInfo[AVAudioSessionRouteChangeReasonKey];
    if (!reasonVal) return;
    impl->OnRouteChange(static_cast<AVAudioSessionRouteChangeReason>(reasonVal.unsignedIntegerValue), impl);
}

- (void)handleMediaServicesReset:(NSNotification*)note {
    (void)note;
    auto impl = _weakImpl.lock();
    if (!impl) return;
    impl->OnMediaServicesReset(impl);
}

@end

namespace DesmumeMetal {

CoreAudioSink::CoreAudioSink() : impl_(std::make_shared<Impl>()) {}

CoreAudioSink::~CoreAudioSink() {
    Stop();
}

bool CoreAudioSink::Start(double sampleRate) {
    if (!impl_) return false;
    std::lock_guard<std::mutex> lk(impl_->lifecycleMutex);
    if (impl_->running) return true;
    impl_->sampleRate = (sampleRate > 8000.0 && sampleRate <= 192000.0) ? sampleRate : 44100.0;
    impl_->interrupted = false;
    impl_->ResetStoppedStateLocked();
    if (!impl_->CreateAndStartAudioUnitLocked()) {
        return false;
    }
    impl_->running = true;
    impl_->SyncMicCaptureLocked(impl_);
    @autoreleasepool {
        RBDesmumeAudioSessionObserver* newObs = [[RBDesmumeAudioSessionObserver alloc] initWithImpl:impl_];
        impl_->observer = newObs;
        if (newObs) {
            NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
            AVAudioSession* session = [AVAudioSession sharedInstance];
            [nc addObserver:newObs
                   selector:@selector(handleInterruption:)
                       name:AVAudioSessionInterruptionNotification
                     object:session];
            [nc addObserver:newObs
                   selector:@selector(handleRouteChange:)
                       name:AVAudioSessionRouteChangeNotification
                     object:session];
            [nc addObserver:newObs
                   selector:@selector(handleMediaServicesReset:)
                       name:AVAudioSessionMediaServicesWereResetNotification
                     object:session];
        }
    }
    return true;
}

void CoreAudioSink::Stop() {
    if (!impl_) return;
    id oldObs = nil;
    {
        std::lock_guard<std::mutex> lk(impl_->lifecycleMutex);
        impl_->running = false;
        impl_->interrupted = false;
        oldObs = impl_->observer;
        impl_->observer = nil;
        impl_->StopMicEngineLocked();
        impl_->DisposeAudioUnitLocked();
        impl_->ResetStoppedStateLocked();
    }
    // Remove observers strictly outside lifecycleMutex to guarantee zero lock-order inversion.
    if (oldObs) {
        @autoreleasepool {
            [[NSNotificationCenter defaultCenter] removeObserver:oldObs];
        }
    }
}

void CoreAudioSink::PushStereoFrames(const int16_t* frames, size_t frameCount) {
    if (!impl_ || !frames || frameCount == 0) return;

    const uint64_t r = impl_->readPos.load(std::memory_order_acquire);
    const uint64_t w = impl_->writePos.load(std::memory_order_relaxed);
    const uint64_t used = (w >= r) ? (w - r) : 0ull;

    if (impl_->fastForward.load(std::memory_order_relaxed) && used >= kFastForwardMaxFrames) {
        impl_->ffDroppedLast = true;
        return;
    }

    const uint64_t freeSpace = (used < kRingFrames) ? (kRingFrames - used) : 0ull;
    const size_t toWrite = std::min<size_t>(frameCount, size_t(freeSpace));
    if (toWrite == 0) {
        impl_->ffDroppedLast = true;
        return;
    }

    const bool applyFadeIn = impl_->ffDroppedLast;
    impl_->ffDroppedLast = false;

    if (!applyFadeIn) {
        // Fast wrapped memcpy in at most 2 contiguous chunks.
        const uint32_t start = uint32_t(w & kRingMask);
        const size_t first = std::min<size_t>(toWrite, size_t(kRingFrames - start));
        std::memcpy(impl_->ring + size_t(start) * 2u, frames, first * 2u * sizeof(int16_t));
        const size_t rem = toWrite - first;
        if (rem > 0) {
            std::memcpy(impl_->ring, frames + first * 2u, rem * 2u * sizeof(int16_t));
        }
    } else {
        const size_t rampN = std::min<size_t>(toWrite, kFfResumeRampFrames);
        for (size_t i = 0; i < toWrite; ++i) {
            const uint32_t idx = uint32_t((w + i) & kRingMask) * 2u;
            if (i < rampN) {
                const float a = float(i + 1u) / float(rampN);
                impl_->ring[idx + 0u] = int16_t(float(frames[i * 2u + 0u]) * a);
                impl_->ring[idx + 1u] = int16_t(float(frames[i * 2u + 1u]) * a);
            } else {
                impl_->ring[idx + 0u] = frames[i * 2u + 0u];
                impl_->ring[idx + 1u] = frames[i * 2u + 1u];
            }
        }
    }

    impl_->writePos.store(w + toWrite, std::memory_order_release);
}

void CoreAudioSink::SetMuted(bool muted) {
    if (impl_) impl_->userMuted.store(muted, std::memory_order_release);
}

void CoreAudioSink::SetPaused(bool paused) {
    if (!impl_) return;
    impl_->paused.store(paused, std::memory_order_release);
    if (paused) {
        std::lock_guard<std::mutex> lk(impl_->lifecycleMutex);
        impl_->SyncMicCaptureLocked(impl_);
    } else {
        impl_->EnsureRunningIfActive(impl_);
    }
}

void CoreAudioSink::SetFastForward(bool fastForward) {
    if (impl_) impl_->fastForward.store(fastForward, std::memory_order_release);
}

void CoreAudioSink::SetVolume(float volume) {
    if (!impl_) return;
    const float clamped = std::isfinite(volume) ? std::clamp(volume, 0.0f, 1.5f) : 1.0f;
    impl_->volume.store(clamped, std::memory_order_release);
}

void CoreAudioSink::ClearBuffer() {
    if (impl_) {
        impl_->RequestLockFreeFlush();
    }
}

void CoreAudioSink::SetRealMicEnabled(bool enabled) {
    if (!impl_) return;
    std::lock_guard<std::mutex> lk(impl_->lifecycleMutex);
    if (impl_->realMicRequested == enabled) return;
    impl_->realMicRequested = enabled;
    impl_->SyncMicCaptureLocked(impl_);
}

uint8_t CoreAudioSink::ReadMicSample() {
    if (!impl_ || !impl_->realMicActive.load(std::memory_order_acquire)) {
        return kDsMicSilence;
    }
    const uint64_t w = impl_->micWritePos.load(std::memory_order_acquire);
    uint64_t r = impl_->micReadPos.load(std::memory_order_relaxed);
    if (r >= w) {
        return kDsMicSilence;
    }
    // Keep mic latency tightly bounded (< 8 ms at 16 kHz) when a game polls intermittently.
    if (w - r > 512ull) {
        r = w - 128ull;
    }
    const uint8_t sample = impl_->micRing[r & kMicRingMask];
    impl_->micReadPos.store(r + 1ull, std::memory_order_release);
    return sample;
}

} // namespace DesmumeMetal
