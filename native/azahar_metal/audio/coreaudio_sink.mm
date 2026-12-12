// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>

#include <cstring>

#include "audio_core/coreaudio_sink.h"
#include "common/logging/log.h"

namespace AudioCore {

namespace {

OSStatus CoreAudioRenderCallback(void* inRefCon, AudioUnitRenderActionFlags* ioActionFlags,
                                 const AudioTimeStamp*, UInt32, UInt32 inNumberFrames,
                                 AudioBufferList* ioData) {
    auto* sink = static_cast<CoreAudioSink*>(inRefCon);
    if (!ioData || ioData->mNumberBuffers == 0) {
        return noErr;
    }
    auto* dst = static_cast<s16*>(ioData->mBuffers[0].mData);
    const std::size_t capacity_frames = ioData->mBuffers[0].mDataByteSize / (sizeof(s16) * 2u);
    const std::size_t frames =
        inNumberFrames < capacity_frames ? static_cast<std::size_t>(inNumberFrames) : capacity_frames;
    if (!sink || !dst || frames == 0) {
        if (dst && frames > 0) {
            std::memset(dst, 0, frames * sizeof(s16) * 2u);
        }
        if (ioActionFlags) {
            *ioActionFlags |= kAudioUnitRenderAction_OutputIsSilence;
        }
        return noErr;
    }

    sink->RenderSamples(dst, frames);
    return noErr;
}

} // namespace

CoreAudioSink::CoreAudioSink(std::string_view) {
    StartAudioUnit();
}

CoreAudioSink::~CoreAudioSink() {
    StopAudioUnit();
}

void CoreAudioSink::SetCallback(std::function<void(s16*, std::size_t)> cb) {
    std::scoped_lock lock{callback_mutex};
    callback = std::move(cb);
}

void CoreAudioSink::SetPaused(bool is_paused) {
    paused.store(is_paused, std::memory_order_release);
}

void CoreAudioSink::RenderSamples(s16* out_buffer, std::size_t frame_count) {
    if (!out_buffer || frame_count == 0) {
        return;
    }
    if (paused.load(std::memory_order_acquire)) {
        std::memset(out_buffer, 0, frame_count * sizeof(s16) * 2u);
        return;
    }
    std::unique_lock lock{callback_mutex, std::try_to_lock};
    if (!lock.owns_lock() || !callback) {
        std::memset(out_buffer, 0, frame_count * sizeof(s16) * 2u);
        return;
    }
    try {
        callback(out_buffer, frame_count);
    } catch (...) {
        std::memset(out_buffer, 0, frame_count * sizeof(s16) * 2u);
    }
}

bool CoreAudioSink::StartAudioUnit() {
    @autoreleasepool {
        AVAudioSession* session = [AVAudioSession sharedInstance];
        NSError* err = nil;
        [session setCategory:AVAudioSessionCategoryPlayback
                 withOptions:AVAudioSessionCategoryOptionMixWithOthers
                       error:&err];
        [session setPreferredIOBufferDuration:0.010 error:&err];
        [session setActive:YES error:&err];

        AudioComponentDescription desc{};
        desc.componentType = kAudioUnitType_Output;
        desc.componentSubType = kAudioUnitSubType_RemoteIO;
        desc.componentManufacturer = kAudioUnitManufacturer_Apple;

        AudioComponent comp = AudioComponentFindNext(nullptr, &desc);
        if (!comp) {
            LOG_ERROR(Audio_Sink, "CoreAudio: RemoteIO AudioComponent not found");
            return false;
        }

        AudioUnit unit = nullptr;
        OSStatus status = AudioComponentInstanceNew(comp, &unit);
        if (status != noErr || !unit) {
            LOG_ERROR(Audio_Sink, "CoreAudio: AudioComponentInstanceNew failed ({})",
                      static_cast<int>(status));
            return false;
        }

        AudioStreamBasicDescription asbd{};
        asbd.mSampleRate = static_cast<Float64>(native_sample_rate);
        asbd.mFormatID = kAudioFormatLinearPCM;
        asbd.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
        asbd.mFramesPerPacket = 1;
        asbd.mChannelsPerFrame = 2;
        asbd.mBitsPerChannel = 16;
        asbd.mBytesPerPacket = 4;
        asbd.mBytesPerFrame = 4;

        status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input,
                                      0, &asbd, sizeof(asbd));
        if (status != noErr) {
            LOG_ERROR(Audio_Sink, "CoreAudio: SetProperty StreamFormat failed ({})",
                      static_cast<int>(status));
            AudioComponentInstanceDispose(unit);
            return false;
        }

        AURenderCallbackStruct cb{};
        cb.inputProc = CoreAudioRenderCallback;
        cb.inputProcRefCon = this;
        status = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback,
                                      kAudioUnitScope_Input, 0, &cb, sizeof(cb));
        if (status != noErr) {
            LOG_ERROR(Audio_Sink, "CoreAudio: SetRenderCallback failed ({})",
                      static_cast<int>(status));
            AudioComponentInstanceDispose(unit);
            return false;
        }

        status = AudioUnitInitialize(unit);
        if (status == noErr) {
            status = AudioOutputUnitStart(unit);
        }
        if (status != noErr) {
            LOG_ERROR(Audio_Sink, "CoreAudio: Initialize/Start failed ({})",
                      static_cast<int>(status));
            AudioUnitUninitialize(unit);
            AudioComponentInstanceDispose(unit);
            return false;
        }

        audio_unit = unit;
        LOG_INFO(Audio_Sink, "CoreAudio: RemoteIO sink started at {} Hz stereo PCM16",
                 native_sample_rate);
        return true;
    }
}

void CoreAudioSink::StopAudioUnit() {
    if (!audio_unit) return;
    AudioUnit unit = static_cast<AudioUnit>(audio_unit);
    audio_unit = nullptr;
    AudioOutputUnitStop(unit);
    AudioUnitUninitialize(unit);
    AudioComponentInstanceDispose(unit);
}

std::vector<std::string> ListCoreAudioSinkDevices() {
    return {"CoreAudio"};
}

} // namespace AudioCore
