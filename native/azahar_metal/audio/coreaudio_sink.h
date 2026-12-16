// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Native Apple CoreAudio (AudioUnit RemoteIO) low-latency stereo PCM16 audio sink.

#pragma once

#include <atomic>
#include <cstddef>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <vector>

#include "audio_core/audio_types.h"
#include "audio_core/sink.h"

namespace AudioCore {

class CoreAudioSink final : public Sink {
public:
    explicit CoreAudioSink(std::string_view device_id);
    ~CoreAudioSink() override;

    unsigned int GetNativeSampleRate() const override {
        return native_sample_rate;
    }

    void SetCallback(std::function<void(s16*, std::size_t)> cb) override;
    void SetPaused(bool paused);

    void RenderSamples(s16* out_buffer, std::size_t frame_count);

private:
    struct SharedUnitState {
        std::mutex unit_mutex;
        std::atomic<bool> paused{false};
        void* audio_unit{nullptr};
        bool unit_running{false};
        bool alive{true};
    };

    bool StartAudioUnit();
    void StopAudioUnit();

    std::mutex callback_mutex;
    std::function<void(s16*, std::size_t)> callback;
    void* interruption_observer{nullptr};
    void* route_observer{nullptr};
    std::shared_ptr<SharedUnitState> state{std::make_shared<SharedUnitState>()};
};

std::vector<std::string> ListCoreAudioSinkDevices();

} // namespace AudioCore
