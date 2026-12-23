// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Lock-free CoreAudio RemoteIO stereo S16 sink (44100 Hz) for DesmumeMetalCore.

#ifndef DESMUME_METAL_CORE_AUDIO_SINK_H
#define DESMUME_METAL_CORE_AUDIO_SINK_H

#include <cstddef>
#include <cstdint>

namespace DesmumeMetal {

class CoreAudioSink {
public:
    CoreAudioSink();
    ~CoreAudioSink();

    CoreAudioSink(const CoreAudioSink&) = delete;
    CoreAudioSink& operator=(const CoreAudioSink&) = delete;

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

} // namespace DesmumeMetal

#endif // DESMUME_METAL_CORE_AUDIO_SINK_H
