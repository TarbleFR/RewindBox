// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native Apple CoreAudio (RemoteIO AudioUnit) 44100 Hz stereo sink for BeetleMetalCore.
// Lock-free SPSC ring buffer between Beetle PSX SPU thread and CoreAudio RT render thread.

#ifndef BEETLE_METAL_CORE_AUDIO_SINK_H
#define BEETLE_METAL_CORE_AUDIO_SINK_H

#include <cstddef>
#include <cstdint>

namespace BeetleMetal {

class CoreAudioSink {
public:
    CoreAudioSink();
    ~CoreAudioSink();

    bool Start(double sampleRate = 44100.0);
    void Stop();
    void PushStereoFrames(const int16_t* frames, size_t frameCount);
    void SetMuted(bool muted);
    void SetVolume(float volume);
    void ClearBuffer();

    struct Impl;

private:
    Impl* impl_ = nullptr;
};

} // namespace BeetleMetal

#endif // BEETLE_METAL_CORE_AUDIO_SINK_H
