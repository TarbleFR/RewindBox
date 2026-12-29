// Copyright 2026 RewindBox
// Licensed under GPL-2.0-or-later.
//
// Lock-free Apple CoreAudio RemoteIO sink + Apple AudioConverter N64 AI resampler.

#ifndef MUPEN_METAL_CORE_AUDIO_SINK_H
#define MUPEN_METAL_CORE_AUDIO_SINK_H

#include <cstddef>
#include <cstdint>
#include <memory>

namespace MupenMetal {

class CoreAudioSink {
public:
    CoreAudioSink();
    ~CoreAudioSink();

    CoreAudioSink(const CoreAudioSink&) = delete;
    CoreAudioSink& operator=(const CoreAudioSink&) = delete;

    bool Start(double outputSampleRate = 44100.0);
    void Stop();

    // Called from N64 AI plugin when DAC rate changes (e.g. 22050, 32000, 33600, 44100 Hz)
    void SetInputSampleRate(unsigned inputSampleRate);

    // Pushes raw N64 big-endian/word-swapped 16-bit stereo AI DMA buffer,
    // resamples via Apple AudioConverter to 44100 Hz stereo S16, and writes lock-free ring.
    void PushN64AiBuffer(const void* data, size_t byteSize);

    // Pushes already-resampled 44100 Hz stereo S16 frames directly.
    void PushStereoFrames(const int16_t* interleavedStereo, size_t frameCount);

    void SetMuted(bool muted);
    void SetPaused(bool paused);
    void SetFastForward(bool fastForward);
    void SetVolume(float volume); // 0.0 .. 1.0
    void Flush();

    struct Impl;

private:
    std::shared_ptr<Impl> impl_;
};

} // namespace MupenMetal

#endif // MUPEN_METAL_CORE_AUDIO_SINK_H
