// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Lock-free CoreAudio RemoteIO stereo S16 sink (44100 Hz) for DesmumeMetalCore
// with Dynamic Rate Control (DRC), click-free envelopes, Fast Forward handling,
// and iOS AVAudioSession interruption/route-change recovery.

#ifndef DESMUME_METAL_CORE_AUDIO_SINK_H
#define DESMUME_METAL_CORE_AUDIO_SINK_H

#include <cstddef>
#include <cstdint>
#include <memory>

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
    void SetPaused(bool paused);
    void SetFastForward(bool fastForward);
    void SetVolume(float volume);
    void ClearBuffer();

    // Optional real iPhone microphone input (AVAudioEngine tap -> lock-free 7-bit DS ADC ring).
    // Safe fallback to silence (0x40) if permission denied or NSMicrophoneUsageDescription missing.
    void SetRealMicEnabled(bool enabled);
    uint8_t ReadMicSample();

    struct Impl;

private:
    std::shared_ptr<Impl> impl_;
};

} // namespace DesmumeMetal

#endif // DESMUME_METAL_CORE_AUDIO_SINK_H
