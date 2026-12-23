// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Lock-free Apple CoreAudio RemoteIO sink (44100 Hz stereo S16) for DesmumeMetalCore.

#import "core_audio_sink.h"

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>

namespace DesmumeMetal {

static constexpr uint32_t kRingFrames = 8192; // ~185 ms at 44100 Hz (power of 2)
static constexpr uint32_t kRingMask = kRingFrames - 1u;

struct CoreAudioSink::Impl {
    AudioComponentInstance unit = nullptr;
    bool running = false;
    int16_t ring[kRingFrames * 2] = {0};
    std::atomic<uint32_t> readPos{0};
    std::atomic<uint32_t> writePos{0};
    std::atomic<bool> muted{false};
    std::atomic<float> volume{1.0f};
};

static OSStatus RenderCallback(void* inRefCon,
                               AudioUnitRenderActionFlags*,
                               const AudioTimeStamp*,
                               UInt32,
                               UInt32 inNumberFrames,
                               AudioBufferList* ioData) {
    auto* impl = reinterpret_cast<CoreAudioSink::Impl*>(inRefCon);
    if (!impl || !ioData || ioData->mNumberBuffers < 1) return noErr;

    int16_t* out = reinterpret_cast<int16_t*>(ioData->mBuffers[0].mData);
    const uint32_t frames = inNumberFrames;
    const bool muted = impl->muted.load(std::memory_order_relaxed);
    const float vol = impl->volume.load(std::memory_order_relaxed);

    uint32_t r = impl->readPos.load(std::memory_order_relaxed);
    const uint32_t w = impl->writePos.load(std::memory_order_acquire);
    const uint32_t avail = w - r;
    const uint32_t toRead = std::min(frames, avail);

    if (muted || vol <= 0.001f || toRead == 0) {
        std::memset(out, 0, size_t(frames) * 2u * sizeof(int16_t));
        impl->readPos.store(r + toRead, std::memory_order_release);
        return noErr;
    }

    if (std::fabs(vol - 1.0f) < 0.001f) {
        for (uint32_t i = 0; i < toRead; ++i) {
            const uint32_t idx = ((r + i) & kRingMask) * 2u;
            out[i * 2u + 0u] = impl->ring[idx + 0u];
            out[i * 2u + 1u] = impl->ring[idx + 1u];
        }
    } else {
        for (uint32_t i = 0; i < toRead; ++i) {
            const uint32_t idx = ((r + i) & kRingMask) * 2u;
            out[i * 2u + 0u] = int16_t(std::clamp(float(impl->ring[idx + 0u]) * vol, -32768.0f, 32767.0f));
            out[i * 2u + 1u] = int16_t(std::clamp(float(impl->ring[idx + 1u]) * vol, -32768.0f, 32767.0f));
        }
    }

    if (toRead < frames) {
        std::memset(out + toRead * 2u, 0, size_t(frames - toRead) * 2u * sizeof(int16_t));
    }
    impl->readPos.store(r + toRead, std::memory_order_release);
    return noErr;
}

CoreAudioSink::CoreAudioSink() : impl_(new Impl()) {}

CoreAudioSink::~CoreAudioSink() {
    Stop();
    delete impl_;
    impl_ = nullptr;
}

bool CoreAudioSink::Start(double sampleRate) {
    if (!impl_ || impl_->running) return true;

    AVAudioSession* session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback
             withOptions:AVAudioSessionCategoryOptionMixWithOthers
                   error:nil];
    [session setPreferredSampleRate:sampleRate error:nil];
    [session setPreferredIOBufferDuration:0.005 error:nil];
    [session setActive:YES error:nil];

    AudioComponentDescription desc{};
    desc.componentType = kAudioUnitType_Output;
    desc.componentSubType = kAudioUnitSubType_RemoteIO;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;

    AudioComponent comp = AudioComponentFindNext(nullptr, &desc);
    if (!comp) return false;
    if (AudioComponentInstanceNew(comp, &impl_->unit) != noErr) return false;

    UInt32 enable = 1;
    AudioUnitSetProperty(impl_->unit, kAudioOutputUnitProperty_EnableIO,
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
    AudioUnitSetProperty(impl_->unit, kAudioUnitProperty_StreamFormat,
                         kAudioUnitScope_Input, 0, &fmt, sizeof(fmt));

    AURenderCallbackStruct cb{};
    cb.inputProc = &RenderCallback;
    cb.inputProcRefCon = impl_;
    AudioUnitSetProperty(impl_->unit, kAudioUnitProperty_SetRenderCallback,
                         kAudioUnitScope_Input, 0, &cb, sizeof(cb));

    if (AudioUnitInitialize(impl_->unit) != noErr) {
        AudioComponentInstanceDispose(impl_->unit);
        impl_->unit = nullptr;
        return false;
    }
    if (AudioOutputUnitStart(impl_->unit) != noErr) {
        AudioUnitUninitialize(impl_->unit);
        AudioComponentInstanceDispose(impl_->unit);
        impl_->unit = nullptr;
        return false;
    }

    impl_->running = true;
    return true;
}

void CoreAudioSink::Stop() {
    if (!impl_ || !impl_->unit) return;
    if (impl_->running) {
        AudioOutputUnitStop(impl_->unit);
        impl_->running = false;
    }
    AudioUnitUninitialize(impl_->unit);
    AudioComponentInstanceDispose(impl_->unit);
    impl_->unit = nullptr;
    ClearBuffer();
}

void CoreAudioSink::PushStereoFrames(const int16_t* frames, size_t frameCount) {
    if (!impl_ || !frames || frameCount == 0) return;
    const uint32_t r = impl_->readPos.load(std::memory_order_acquire);
    uint32_t w = impl_->writePos.load(std::memory_order_relaxed);
    const uint32_t freeSpace = kRingFrames - (w - r);
    const uint32_t toWrite = std::min<uint32_t>((uint32_t)frameCount, freeSpace);
    for (uint32_t i = 0; i < toWrite; ++i) {
        const uint32_t idx = ((w + i) & kRingMask) * 2u;
        impl_->ring[idx + 0u] = frames[i * 2u + 0u];
        impl_->ring[idx + 1u] = frames[i * 2u + 1u];
    }
    impl_->writePos.store(w + toWrite, std::memory_order_release);
}

void CoreAudioSink::SetMuted(bool muted) {
    if (impl_) impl_->muted.store(muted, std::memory_order_relaxed);
}

void CoreAudioSink::SetVolume(float volume) {
    if (impl_) impl_->volume.store(std::clamp(volume, 0.0f, 1.5f), std::memory_order_relaxed);
}

void CoreAudioSink::ClearBuffer() {
    if (!impl_) return;
    impl_->readPos.store(0, std::memory_order_relaxed);
    impl_->writePos.store(0, std::memory_order_relaxed);
}

} // namespace DesmumeMetal
