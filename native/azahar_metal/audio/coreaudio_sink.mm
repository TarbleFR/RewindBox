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
    std::scoped_lock ulock{unit_mutex};
    if (!audio_unit) return;
    AudioUnit unit = static_cast<AudioUnit>(audio_unit);
    if (is_paused) {
        if (unit_running) {
            AudioOutputUnitStop(unit);
            unit_running = false;
        }
    } else if (!unit_running) {
        @autoreleasepool {
            NSError* err = nil;
            [[AVAudioSession sharedInstance] setActive:YES error:&err];
            if (AudioOutputUnitStart(unit) == noErr) {
                unit_running = true;
            }
        }
    }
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
    std::scoped_lock ulock{unit_mutex};
    if (audio_unit) return true;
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
        if (status == noErr && !paused.load(std::memory_order_acquire)) {
            status = AudioOutputUnitStart(unit);
            if (status == noErr) {
                unit_running = true;
            }
        }
        if (status != noErr) {
            LOG_ERROR(Audio_Sink, "CoreAudio: Initialize/Start failed ({})",
                      static_cast<int>(status));
            AudioUnitUninitialize(unit);
            AudioComponentInstanceDispose(unit);
            return false;
        }

        audio_unit = unit;

        NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
        CoreAudioSink* sink = this;
        auto alive = alive_flag;
        alive->store(true, std::memory_order_release);
        id int_obs = [nc addObserverForName:AVAudioSessionInterruptionNotification
                                     object:session
                                      queue:nil
                                 usingBlock:^(NSNotification* note) {
                                     if (!alive->load(std::memory_order_acquire)) return;
                                     const NSUInteger type =
                                         [note.userInfo[AVAudioSessionInterruptionTypeKey]
                                             unsignedIntegerValue];
                                     std::scoped_lock lk{sink->unit_mutex};
                                     if (!alive->load(std::memory_order_acquire) ||
                                         !sink->audio_unit) {
                                         return;
                                     }
                                     AudioUnit u = static_cast<AudioUnit>(sink->audio_unit);
                                     if (type == AVAudioSessionInterruptionTypeBegan) {
                                         if (sink->unit_running) {
                                             AudioOutputUnitStop(u);
                                             sink->unit_running = false;
                                         }
                                     } else if (type == AVAudioSessionInterruptionTypeEnded &&
                                                !sink->paused.load(std::memory_order_acquire) &&
                                                !sink->unit_running) {
                                         NSError* ierr = nil;
                                         [[AVAudioSession sharedInstance] setActive:YES error:&ierr];
                                         if (AudioOutputUnitStart(u) == noErr) {
                                             sink->unit_running = true;
                                         }
                                     }
                                 }];
        interruption_observer = (__bridge_retained void*)int_obs;

        id route_obs = [nc addObserverForName:AVAudioSessionRouteChangeNotification
                                       object:session
                                        queue:nil
                                   usingBlock:^(NSNotification*) {
                                       if (!alive->load(std::memory_order_acquire)) return;
                                       std::scoped_lock lk{sink->unit_mutex};
                                       if (!alive->load(std::memory_order_acquire) ||
                                           !sink->audio_unit ||
                                           sink->paused.load(std::memory_order_acquire) ||
                                           sink->unit_running) {
                                           return;
                                       }
                                       NSError* rerr = nil;
                                       [[AVAudioSession sharedInstance] setActive:YES error:&rerr];
                                       if (AudioOutputUnitStart(static_cast<AudioUnit>(
                                               sink->audio_unit)) == noErr) {
                                           sink->unit_running = true;
                                       }
                                   }];
        route_observer = (__bridge_retained void*)route_obs;

        LOG_INFO(Audio_Sink, "CoreAudio: RemoteIO sink started at {} Hz stereo PCM16",
                 native_sample_rate);
        return true;
    }
}

void CoreAudioSink::StopAudioUnit() {
    alive_flag->store(false, std::memory_order_release);
    void* int_obs = nullptr;
    void* rt_obs = nullptr;
    {
        std::scoped_lock ulock{unit_mutex};
        int_obs = interruption_observer;
        interruption_observer = nullptr;
        rt_obs = route_observer;
        route_observer = nullptr;
    }
    @autoreleasepool {
        NSNotificationCenter* nc = [NSNotificationCenter defaultCenter];
        if (int_obs) {
            id obs = (__bridge_transfer id)int_obs;
            [nc removeObserver:obs];
        }
        if (rt_obs) {
            id obs = (__bridge_transfer id)rt_obs;
            [nc removeObserver:obs];
        }
    }
    std::scoped_lock ulock{unit_mutex};
    if (!audio_unit) return;
    AudioUnit unit = static_cast<AudioUnit>(audio_unit);
    audio_unit = nullptr;
    if (unit_running) {
        AudioOutputUnitStop(unit);
        unit_running = false;
    }
    AudioUnitUninitialize(unit);
    AudioComponentInstanceDispose(unit);
}

std::vector<std::string> ListCoreAudioSinkDevices() {
    return {"CoreAudio"};
}

} // namespace AudioCore
