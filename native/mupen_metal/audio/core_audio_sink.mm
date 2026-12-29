// Copyright 2026 RewindBox
// Licensed under GPL-2.0-or-later.
//
// Lock-free SPSC Apple CoreAudio RemoteIO sink (44100 Hz stereo S16) +
// Apple AudioConverter hardware-quality N64 AI sample-rate conversion.

#import "core_audio_sink.h"

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <mutex>
#include <vector>

namespace MupenMetal {

static constexpr uint32_t kRingFrames = 16384u;          // ~371 ms at 44100 Hz
static constexpr uint64_t kRingMask = kRingFrames - 1u;
static constexpr uint64_t kTargetFrames = 2048u;         // ~46 ms steady target
static constexpr uint64_t kPrimeFrames = 1024u;          // ~23 ms startup prime
static constexpr uint64_t kRecoverFrames = 640u;         // ~14.5 ms underrun recovery
static constexpr uint64_t kHighWaterFrames = 5120u;      // ~116 ms catch-up
static constexpr uint64_t kFastForwardMaxFrames = 3072u; // ~70 ms FF cap
static constexpr float    kRampSamples = 176.0f;         // ~4 ms click-free ramp
static constexpr double   kMaxDrcSkew = 0.005;           // +/-0.5% dynamic rate control
static constexpr double   kDrcAlpha = 0.04;
static constexpr float    kUnderrunDecay = 0.94f;
static constexpr size_t   kConverterMargin = 64u;

static inline float CatmullRom(float ym1, float y0, float y1, float y2, float t) {
    const float c0 = y0;
    const float c1 = 0.5f * (y1 - ym1);
    const float c2 = ym1 - 2.5f * y0 + 2.0f * y1 - 0.5f * y2;
    const float c3 = 0.5f * (y2 - ym1) + 1.5f * (y0 - y1);
    return ((c3 * t + c2) * t + c1) * t + c0;
}

struct ConverterFeedCtx {
    const int16_t* data = nullptr;
    size_t framesLeft = 0;
};

static OSStatus ConverterInputCallback(AudioConverterRef /*conv*/,
                                       UInt32* ioNumberDataPackets,
                                       AudioBufferList* ioData,
                                       AudioStreamPacketDescription** /*outDesc*/,
                                       void* inUserData) {
    auto* ctx = static_cast<ConverterFeedCtx*>(inUserData);
    if (!ctx || ctx->framesLeft == 0) {
        *ioNumberDataPackets = 0;
        return noErr;
    }
    const UInt32 n = std::min<UInt32>(*ioNumberDataPackets, UInt32(ctx->framesLeft));
    ioData->mBuffers[0].mData = const_cast<int16_t*>(ctx->data);
    ioData->mBuffers[0].mDataByteSize = n * 4u;
    ioData->mBuffers[0].mNumberChannels = 2;
    ctx->data += size_t(n) * 2u;
    ctx->framesLeft -= n;
    *ioNumberDataPackets = n;
    return noErr;
}

static OSStatus RenderCallback(void* inRefCon,
                               AudioUnitRenderActionFlags* ioActionFlags,
                               const AudioTimeStamp* inTimeStamp,
                               UInt32 inBusNumber,
                               UInt32 inNumberFrames,
                               AudioBufferList* ioData);

struct CoreAudioSink::Impl {
    std::mutex lifecycleMutex;
    AudioComponentInstance unit = nullptr;
    id observer = nil;
    double outputRate = 44100.0;
    bool running = false;
    bool unitStarted = false;
    bool interrupted = false;

    // Producer-side Apple AudioConverter state (emulation thread only)
    AudioConverterRef converter = nullptr;
    unsigned converterInRate = 0;
    unsigned requestedInRate = 33600;
    std::vector<int16_t> convInBuf;
    std::vector<int16_t> convOutBuf;
    size_t convInFrames = 0;

    // Lock-free SPSC ring
    alignas(64) int16_t ring[kRingFrames * 2u] = {0};
    alignas(64) std::atomic<uint64_t> readPos{0};
    alignas(64) std::atomic<uint64_t> writePos{0};
    std::atomic<uint64_t> flushTargetPos{0};
    std::atomic<uint32_t> flushSeq{0};
    std::atomic<bool> userMuted{false};
    std::atomic<bool> paused{false};
    std::atomic<bool> fastForward{false};
    std::atomic<float> volume{1.0f};

    // Audio render thread state
    uint32_t observedFlushSeq = 0;
    double fracPos = 0.0;
    double smoothedErr = 0.0;
    float prevL = 0.0f, prevR = 0.0f;
    bool hasPrev = false;
    float lastOutL = 0.0f, lastOutR = 0.0f;
    float gainEnv = 0.0f;
    bool primed = false;
    bool postUnderrun = false;

    void RequestFlush() {
        const uint64_t w = writePos.load(std::memory_order_acquire);
        flushTargetPos.store(w, std::memory_order_release);
        flushSeq.fetch_add(1u, std::memory_order_acq_rel);
    }

    void ResetRenderLocked(uint64_t newReadPos) {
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
    }

    void DisposeConverter() {
        if (converter) {
            AudioConverterDispose(converter);
            converter = nullptr;
        }
        converterInRate = 0;
        convInFrames = 0;
    }

    bool EnsureConverter(unsigned inRate) {
        inRate = std::clamp<unsigned>(inRate, 8000u, 96000u);
        if (converter && converterInRate == inRate) return true;
        DisposeConverter();

        AudioStreamBasicDescription inDesc{};
        inDesc.mSampleRate = double(inRate);
        inDesc.mFormatID = kAudioFormatLinearPCM;
        inDesc.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
        inDesc.mBytesPerPacket = 4;
        inDesc.mFramesPerPacket = 1;
        inDesc.mBytesPerFrame = 4;
        inDesc.mChannelsPerFrame = 2;
        inDesc.mBitsPerChannel = 16;

        AudioStreamBasicDescription outDesc = inDesc;
        outDesc.mSampleRate = outputRate;

        if (AudioConverterNew(&inDesc, &outDesc, &converter) != noErr || !converter) {
            converter = nullptr;
            return false;
        }
        UInt32 quality = kAudioConverterQuality_High;
        AudioConverterSetProperty(converter, kAudioConverterSampleRateConverterQuality, sizeof(quality), &quality);
        UInt32 prime = kConverterPrimeMethod_None;
        AudioConverterSetProperty(converter, kAudioConverterPrimeMethod, sizeof(prime), &prime);
        converterInRate = inRate;
        convInFrames = 0;
        return true;
    }

    void DisposeUnitLocked() {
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

    bool CreateAndStartUnitLocked() {
        @autoreleasepool {
            AVAudioSession* session = [AVAudioSession sharedInstance];
            [session setCategory:AVAudioSessionCategoryPlayback
                     withOptions:AVAudioSessionCategoryOptionMixWithOthers
                           error:nil];
            [session setPreferredSampleRate:outputRate error:nil];
            [session setPreferredIOBufferDuration:0.005 error:nil];
            [session setActive:YES error:nil];
        }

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

        AudioStreamBasicDescription asbd{};
        asbd.mSampleRate = outputRate;
        asbd.mFormatID = kAudioFormatLinearPCM;
        asbd.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
        asbd.mBytesPerPacket = 4;
        asbd.mFramesPerPacket = 1;
        asbd.mBytesPerFrame = 4;
        asbd.mChannelsPerFrame = 2;
        asbd.mBitsPerChannel = 16;

        if (AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                 &asbd, sizeof(asbd)) != noErr) {
            DisposeUnitLocked();
            return false;
        }

        AURenderCallbackStruct cb{};
        cb.inputProc = RenderCallback;
        cb.inputProcRefCon = this;
        if (AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                 &cb, sizeof(cb)) != noErr) {
            DisposeUnitLocked();
            return false;
        }

        if (AudioUnitInitialize(unit) != noErr) {
            DisposeUnitLocked();
            return false;
        }
        if (AudioOutputUnitStart(unit) != noErr) {
            DisposeUnitLocked();
            return false;
        }
        unitStarted = true;
        return true;
    }
};

static OSStatus RenderCallback(void* inRefCon,
                               AudioUnitRenderActionFlags* /*ioActionFlags*/,
                               const AudioTimeStamp* /*inTimeStamp*/,
                               UInt32 /*inBusNumber*/,
                               UInt32 inNumberFrames,
                               AudioBufferList* ioData) {
    auto* impl = static_cast<CoreAudioSink::Impl*>(inRefCon);
    if (!impl || !ioData || ioData->mNumberBuffers == 0) return noErr;
    auto* out = static_cast<int16_t*>(ioData->mBuffers[0].mData);
    if (!out) return noErr;

    const uint32_t seq = impl->flushSeq.load(std::memory_order_acquire);
    if (seq != impl->observedFlushSeq) {
        impl->observedFlushSeq = seq;
        const uint64_t tgt = impl->flushTargetPos.load(std::memory_order_acquire);
        impl->readPos.store(tgt, std::memory_order_release);
        impl->fracPos = 0.0;
        impl->primed = false;
        impl->postUnderrun = false;
        impl->hasPrev = false;
    }

    const bool silent = impl->paused.load(std::memory_order_acquire) ||
                        impl->userMuted.load(std::memory_order_acquire);
    const bool ff = impl->fastForward.load(std::memory_order_acquire);
    const float targetGain = silent ? 0.0f : (ff ? std::min(impl->volume.load(std::memory_order_relaxed), 0.70f)
                                                 : impl->volume.load(std::memory_order_relaxed));

    uint64_t r = impl->readPos.load(std::memory_order_relaxed);
    const uint64_t w = impl->writePos.load(std::memory_order_acquire);
    uint64_t avail = (w >= r) ? (w - r) : 0;

    if (!impl->primed) {
        const uint64_t need = impl->postUnderrun ? kRecoverFrames : kPrimeFrames;
        if (avail < need || silent) {
            for (UInt32 i = 0; i < inNumberFrames; ++i) {
                impl->lastOutL *= kUnderrunDecay;
                impl->lastOutR *= kUnderrunDecay;
                out[i * 2 + 0] = int16_t(std::clamp(impl->lastOutL, -32768.0f, 32767.0f));
                out[i * 2 + 1] = int16_t(std::clamp(impl->lastOutR, -32768.0f, 32767.0f));
            }
            return noErr;
        }
        impl->primed = true;
        impl->postUnderrun = false;
    }

    // Soft catch-up if producer outpaced audio thread
    const uint64_t maxFill = ff ? kFastForwardMaxFrames : kHighWaterFrames;
    if (avail > maxFill) {
        r = w - kTargetFrames;
        avail = kTargetFrames;
        impl->fracPos = 0.0;
    }

    // Gentle Dynamic Rate Control (+/-0.5%)
    const double err = (double(avail) - double(kTargetFrames)) / double(kTargetFrames);
    impl->smoothedErr = impl->smoothedErr * (1.0 - kDrcAlpha) + err * kDrcAlpha;
    const double step = 1.0 + std::clamp(impl->smoothedErr * kMaxDrcSkew, -kMaxDrcSkew, kMaxDrcSkew);
    const float rampDelta = 1.0f / kRampSamples;

    for (UInt32 i = 0; i < inNumberFrames; ++i) {
        if (impl->gainEnv < targetGain) impl->gainEnv = std::min(targetGain, impl->gainEnv + rampDelta);
        else if (impl->gainEnv > targetGain) impl->gainEnv = std::max(targetGain, impl->gainEnv - rampDelta);

        if (r + 3u > w) {
            impl->primed = false;
            impl->postUnderrun = true;
            impl->lastOutL *= kUnderrunDecay;
            impl->lastOutR *= kUnderrunDecay;
            out[i * 2 + 0] = int16_t(std::clamp(impl->lastOutL, -32768.0f, 32767.0f));
            out[i * 2 + 1] = int16_t(std::clamp(impl->lastOutR, -32768.0f, 32767.0f));
            continue;
        }

        const uint64_t i0 = (r + 0u) & kRingMask;
        const uint64_t i1 = (r + 1u) & kRingMask;
        const uint64_t i2 = (r + 2u) & kRingMask;
        const float y0L = float(impl->ring[i0 * 2 + 0]);
        const float y0R = float(impl->ring[i0 * 2 + 1]);
        const float ym1L = impl->hasPrev ? impl->prevL : y0L;
        const float ym1R = impl->hasPrev ? impl->prevR : y0R;
        const float y1L = float(impl->ring[i1 * 2 + 0]);
        const float y1R = float(impl->ring[i1 * 2 + 1]);
        const float y2L = float(impl->ring[i2 * 2 + 0]);
        const float y2R = float(impl->ring[i2 * 2 + 1]);

        const float t = float(impl->fracPos);
        const float sL = CatmullRom(ym1L, y0L, y1L, y2L, t) * impl->gainEnv;
        const float sR = CatmullRom(ym1R, y0R, y1R, y2R, t) * impl->gainEnv;
        impl->lastOutL = sL;
        impl->lastOutR = sR;
        out[i * 2 + 0] = int16_t(std::clamp(sL, -32768.0f, 32767.0f));
        out[i * 2 + 1] = int16_t(std::clamp(sR, -32768.0f, 32767.0f));

        impl->fracPos += step;
        while (impl->fracPos >= 1.0) {
            impl->prevL = float(impl->ring[(r & kRingMask) * 2 + 0]);
            impl->prevR = float(impl->ring[(r & kRingMask) * 2 + 1]);
            impl->hasPrev = true;
            ++r;
            impl->fracPos -= 1.0;
        }
    }

    impl->readPos.store(r, std::memory_order_release);
    return noErr;
}

CoreAudioSink::CoreAudioSink() : impl_(std::make_shared<Impl>()) {
    impl_->convInBuf.resize(8192u * 2u, 0);
    impl_->convOutBuf.resize(16384u * 2u, 0);
}

CoreAudioSink::~CoreAudioSink() {
    Stop();
}

bool CoreAudioSink::Start(double outputSampleRate) {
    std::lock_guard<std::mutex> lock(impl_->lifecycleMutex);
    if (impl_->running) return true;
    impl_->outputRate = (outputSampleRate >= 22050.0 && outputSampleRate <= 96000.0) ? outputSampleRate : 44100.0;
    impl_->writePos.store(0, std::memory_order_relaxed);
    impl_->flushTargetPos.store(0, std::memory_order_relaxed);
    impl_->flushSeq.store(0, std::memory_order_relaxed);
    impl_->ResetRenderLocked(0);

    if (!impl_->CreateAndStartUnitLocked()) {
        return false;
    }
    impl_->running = true;

    std::weak_ptr<Impl> weakImpl = impl_;
    impl_->observer = [NSNotificationCenter.defaultCenter
        addObserverForName:AVAudioSessionInterruptionNotification
                    object:AVAudioSession.sharedInstance
                     queue:nil
                usingBlock:^(NSNotification* note) {
        auto s = weakImpl.lock();
        if (!s) return;
        const NSUInteger type = [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
        std::lock_guard<std::mutex> lk(s->lifecycleMutex);
        if (!s->running) return;
        if (type == AVAudioSessionInterruptionTypeBegan) {
            s->interrupted = true;
            if (s->unit && s->unitStarted) {
                AudioOutputUnitStop(s->unit);
                s->unitStarted = false;
            }
        } else if (type == AVAudioSessionInterruptionTypeEnded) {
            s->interrupted = false;
            s->DisposeUnitLocked();
            s->ResetRenderLocked(s->writePos.load(std::memory_order_acquire));
            s->CreateAndStartUnitLocked();
        }
    }];
    return true;
}

void CoreAudioSink::Stop() {
    std::lock_guard<std::mutex> lock(impl_->lifecycleMutex);
    if (impl_->observer) {
        [NSNotificationCenter.defaultCenter removeObserver:impl_->observer];
        impl_->observer = nil;
    }
    impl_->DisposeUnitLocked();
    impl_->DisposeConverter();
    impl_->running = false;
}

void CoreAudioSink::SetInputSampleRate(unsigned inputSampleRate) {
    if (inputSampleRate >= 4000u && inputSampleRate <= 96000u) {
        impl_->requestedInRate = inputSampleRate;
    }
}

void CoreAudioSink::PushN64AiBuffer(const void* data, size_t byteSize) {
    if (!data || byteSize < 4u) return;
    const size_t frames = byteSize / 4u;
    const unsigned inRate = impl_->requestedInRate;
    if (!impl_->EnsureConverter(inRate)) return;

    const size_t maxInFrames = impl_->convInBuf.size() / 2u;
    if (impl_->convInFrames + frames > maxInFrames) {
        const size_t drop = std::min(impl_->convInFrames, (impl_->convInFrames + frames) - maxInFrames);
        if (drop > 0 && drop < impl_->convInFrames) {
            std::memmove(impl_->convInBuf.data(),
                         impl_->convInBuf.data() + drop * 2u,
                         (impl_->convInFrames - drop) * 4u);
        }
        impl_->convInFrames -= drop;
    }

    // N64 AI RDRAM word-swap: swap 16-bit L/R halves of each 32-bit word
    const auto* src = static_cast<const uint8_t*>(data);
    int16_t* dst = impl_->convInBuf.data() + impl_->convInFrames * 2u;
    for (size_t i = 0; i < frames; ++i) {
        uint32_t v;
        std::memcpy(&v, src + i * 4u, 4u);
        v = (v >> 16) | (v << 16);
        std::memcpy(dst + i * 2u, &v, 4u);
    }
    impl_->convInFrames += frames;

    if (impl_->convInFrames <= kConverterMargin) return;
    const size_t feedFrames = impl_->convInFrames - kConverterMargin;

    const double ratio = impl_->outputRate / double(inRate);
    UInt32 outFrames = UInt32(std::floor(double(feedFrames) * ratio));
    const UInt32 maxOut = UInt32(impl_->convOutBuf.size() / 2u);
    if (outFrames > maxOut) outFrames = maxOut;
    if (outFrames == 0) return;

    ConverterFeedCtx ctx{impl_->convInBuf.data(), feedFrames};
    AudioBufferList outList{};
    outList.mNumberBuffers = 1;
    outList.mBuffers[0].mNumberChannels = 2;
    outList.mBuffers[0].mData = impl_->convOutBuf.data();
    outList.mBuffers[0].mDataByteSize = outFrames * 4u;

    const OSStatus err = AudioConverterFillComplexBuffer(
        impl_->converter, ConverterInputCallback, &ctx, &outFrames, &outList, nullptr);
    const size_t consumed = feedFrames - ctx.framesLeft;
    if (consumed > 0 && consumed <= impl_->convInFrames) {
        const size_t rem = impl_->convInFrames - consumed;
        if (rem > 0) {
            std::memmove(impl_->convInBuf.data(), impl_->convInBuf.data() + consumed * 2u, rem * 4u);
        }
        impl_->convInFrames = rem;
    }
    if (err == noErr && outFrames > 0) {
        PushStereoFrames(impl_->convOutBuf.data(), outFrames);
    }
}

void CoreAudioSink::PushStereoFrames(const int16_t* interleavedStereo, size_t frameCount) {
    if (!interleavedStereo || frameCount == 0) return;
    if (impl_->paused.load(std::memory_order_relaxed)) return;

    uint64_t w = impl_->writePos.load(std::memory_order_relaxed);
    const uint64_t r = impl_->readPos.load(std::memory_order_acquire);
    const uint64_t freeSpace = (w >= r && (w - r) < kRingFrames) ? (kRingFrames - (w - r) - 1u) : 0u;
    if (freeSpace == 0) return;

    const size_t toWrite = std::min<size_t>(frameCount, size_t(freeSpace));
    for (size_t i = 0; i < toWrite; ++i) {
        const uint64_t idx = (w & kRingMask) * 2u;
        impl_->ring[idx + 0] = interleavedStereo[i * 2 + 0];
        impl_->ring[idx + 1] = interleavedStereo[i * 2 + 1];
        ++w;
    }
    impl_->writePos.store(w, std::memory_order_release);
}

void CoreAudioSink::SetMuted(bool muted) { impl_->userMuted.store(muted, std::memory_order_release); }
void CoreAudioSink::SetPaused(bool paused) { impl_->paused.store(paused, std::memory_order_release); }
void CoreAudioSink::SetFastForward(bool ff) { impl_->fastForward.store(ff, std::memory_order_release); }
void CoreAudioSink::SetVolume(float vol) { impl_->volume.store(std::clamp(vol, 0.0f, 1.0f), std::memory_order_release); }
void CoreAudioSink::Flush() { impl_->RequestFlush(); }

} // namespace MupenMetal
