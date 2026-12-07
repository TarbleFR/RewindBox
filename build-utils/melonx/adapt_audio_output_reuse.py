"""The audio output converts PCM16 into one array per session and reuses its snapshots; no flush array (every title).

Measured (IPA 895 capture 8df1c7cb, Hogwarts Legacy; the engine's performance lines already received, no new counter):
the Horizon audio service thread (HLE.OsThread.11: audout and audren) allocates 0.56 to 0.74 MiB/s (median 0.70) of
managed memory in each of the 61 windows that report it, 1.2 to 16 % (median 5.7 %) of all the managed memory the
process allocates in the same window (median 12.5 MiB/s). The launch journal shows every output session of the run
opened in PcmInt16 on a device that only plays PcmFloat ("conversion to PcmFloat will happen"; Apple AVAudioEngine,
48 kHz, 2 channels): the audio renderer's two devices at the start, the game's audout session 12 s later.

What the code shows (CompatLayerHardwareDeviceSession.cs, HardwareDeviceSessionOutputBase.cs, AudioDeviceSession.cs,
HardwareDeviceImpl.cs, AppleHardwareDeviceSession.cs): for every audout buffer, the registration reads the guest
samples into a new array (GetBufferSamples), QueueBuffer converts them into a second new array twice that size, and
FlushToHardware allocates an array of the buffers it queues, at every append and every update, empty or not. The audio
renderer's sink (HardwareDeviceImpl, on the AudioProcessor thread) queues a 5-ms block that QueueBuffer converts into a
new 1,920-byte array, 200 times a second per active renderer. The real session reads Data only during its QueueBuffer:
Apple copies it into an AVAudioPCMBuffer and keeps the HostTag (OpenAL, SDL3 and SoundIo copy it too); nothing reads
a buffer's Data once it is queued.

Change (CompatLayerHardwareDeviceSession.cs, AudioDeviceSession.cs; every title whose PCM16 output is converted, so
every title on iOS):
- QueueBuffer converts into an array the session keeps (replaced only when the size changes, kept up to 512 KiB; the
  conversion writes every byte of it), lends it as the buffer's Data for the real session's QueueBuffer call, then
  gives the buffer its own samples back;
- a buffer registered for conversion without a downmix takes its PCM16 snapshot from the session's free snapshots of
  that size (at most 4, up to 256 KiB each) instead of a new array, read from the guest at the same point as before;
  the session tracks it (at most 8) until QueueBuffer has converted it, then the buffer's Data becomes null and the
  snapshot is free again. A buffer unregistered before its conversion keeps its snapshot (a null one is passed on as
  before: every backend ignores it); an untracked snapshot, a downmix, the same format, no data or a larger buffer
  keep the delivered path;
- FlushToHardware holds the buffers it queues (at most 4) in a stack array instead of a new one: same order, same
  counters, same calls.
One lock per session guards the kept arrays (uncontended: the audout calls run under the output system's lock, the
renderer's sink on its single thread).

What stays: the samples read, converted and played, and when the guest's are read; the downmix (it allocates as
before); the AudioBuffer objects (each queued one keeps its own HostTag); Opus decoding (HLE.OsThread.15), which
allocates inside Concentus; the Apple backend, the renderer and the IPC layer.

Not measured: no iPhone has run this code. Expected from the code, for 48 kHz stereo audout, 192,000 bytes/s of PCM16
snapshots and 384,000 bytes/s of float arrays less on the audio service thread, and 1,944 bytes less per 5-ms block
on the AudioProcessor thread (about 0.37 MiB/s per active renderer). To be read on a capture: the allocKiB of
HLE.OsThread.11, the managed allocation and collection counts, and audio heard without glitch. No gain is claimed.

Fail closed: both files must be the upstream ones (no other adapter changes them). Rollback: drop this adapter from
prepare_embedded.py and ORDER.
"""
import hashlib

from adapt_session import once

COMPAT = 'src/Ryujinx.Audio/Backends/CompatLayer/CompatLayerHardwareDeviceSession.cs'
DEVICE = 'src/Ryujinx.Audio/Common/AudioDeviceSession.cs'
# The preparation of Core ffd1805bc: both files as upstream has them.
BASELINE = {
    COMPAT: 'a0fcfee57d49ecc75aeac8860bbfbae318a34056aaa9fad881438fd860f21d8d',
    DEVICE: '5a5bbf2545bec961da9b7bab5326ed3844c0382350899af8e6d719a088767072',
}

USING_OLD = '''using System;
using System.Runtime.InteropServices;

namespace Ryujinx.Audio.Backends.CompatLayer
'''
USING_NEW = '''using System;
using System.Runtime.InteropServices;
using System.Threading;

namespace Ryujinx.Audio.Backends.CompatLayer
'''

FIELDS_OLD = '''        private readonly uint _userChannelCount;

        public CompatLayerHardwareDeviceSession('''
FIELDS_NEW = '''        private readonly uint _userChannelCount;

        // RewindBox (adapt_audio_output_reuse): the converted samples are lent to the real session for its QueueBuffer
        // call only (every backend copies them there), so one array per session serves every buffer. The PCM16 snapshot
        // of a buffer registered for conversion is tracked until its conversion has read it, then taken again by a later
        // registration of the same size.
        private const int TrackedSnapshotCount = 8;
        private const int PooledSnapshotCount = 4;
        private const ulong PooledSnapshotSizeMax = 256 * 1024;
        private const int ConvertedSamplesSizeMax = 512 * 1024;

        private readonly Lock _reuseLock = new();
        private readonly byte[][] _trackedSnapshots = new byte[TrackedSnapshotCount][];
        private readonly byte[][] _pooledSnapshots = new byte[PooledSnapshotCount][];
        private byte[] _convertedSamples;
        private int _trackedSnapshotCursor;
        private int _pooledSnapshotCount;
        private int _pooledSnapshotSize;

        public CompatLayerHardwareDeviceSession('''

QUEUE_OLD = '''                int userSampleCount = buffer.Data.Length / BackendHelper.GetSampleSize(_userSampleFormat);

                ReadOnlySpan<short> samples = MemoryMarshal.Cast<byte, short>(buffer.Data);
                byte[] convertedSamples = new byte[BackendHelper.GetSampleSize(realSampleFormat) * userSampleCount];

                switch (realSampleFormat)
                {
                    case SampleFormat.PcmInt8:
                        PcmHelper.ConvertSampleToPcm8(MemoryMarshal.Cast<byte, sbyte>(new Span<byte>(convertedSamples)), samples);
                        break;
                    case SampleFormat.PcmInt24:
                        PcmHelper.ConvertSampleToPcm24(convertedSamples, samples);
                        break;
                    case SampleFormat.PcmInt32:
                        PcmHelper.ConvertSampleToPcm32(MemoryMarshal.Cast<byte, int>(new Span<byte>(convertedSamples)), samples);
                        break;
                    case SampleFormat.PcmFloat:
                        PcmHelper.ConvertSampleToPcmFloat(MemoryMarshal.Cast<byte, float>(new Span<byte>(convertedSamples)), samples);
                        break;
                    default:
                        throw new NotImplementedException($"Sample format conversion from {_userSampleFormat} to {realSampleFormat} not implemented.");
                }

                buffer.Data = convertedSamples;
            }

            _realSession.QueueBuffer(buffer);
        }
'''
QUEUE_NEW = '''                byte[] userSamples = buffer.Data;
                int userSampleCount = userSamples.Length / BackendHelper.GetSampleSize(_userSampleFormat);

                ReadOnlySpan<short> samples = MemoryMarshal.Cast<byte, short>(userSamples);
                int convertedSize = BackendHelper.GetSampleSize(realSampleFormat) * userSampleCount;

                lock (_reuseLock)
                {
                    // RewindBox (adapt_audio_output_reuse): kept per session (up to 512 KiB); the conversion writes every
                    // byte of it.
                    byte[] convertedSamples = _convertedSamples;

                    if (convertedSamples == null || convertedSamples.Length != convertedSize)
                    {
                        convertedSamples = new byte[convertedSize];

                        if (convertedSize <= ConvertedSamplesSizeMax)
                        {
                            _convertedSamples = convertedSamples;
                        }
                    }

                    switch (realSampleFormat)
                    {
                        case SampleFormat.PcmInt8:
                            PcmHelper.ConvertSampleToPcm8(MemoryMarshal.Cast<byte, sbyte>(new Span<byte>(convertedSamples)), samples);
                            break;
                        case SampleFormat.PcmInt24:
                            PcmHelper.ConvertSampleToPcm24(convertedSamples, samples);
                            break;
                        case SampleFormat.PcmInt32:
                            PcmHelper.ConvertSampleToPcm32(MemoryMarshal.Cast<byte, int>(new Span<byte>(convertedSamples)), samples);
                            break;
                        case SampleFormat.PcmFloat:
                            PcmHelper.ConvertSampleToPcmFloat(MemoryMarshal.Cast<byte, float>(new Span<byte>(convertedSamples)), samples);
                            break;
                        default:
                            throw new NotImplementedException($"Sample format conversion from {_userSampleFormat} to {realSampleFormat} not implemented.");
                    }

                    // Lent for the call only: the real session copies the samples before it returns.
                    buffer.Data = convertedSamples;

                    try
                    {
                        _realSession.QueueBuffer(buffer);
                    }
                    finally
                    {
                        buffer.Data = userSamples;
                    }

                    // The conversion has read the snapshot: a tracked one leaves the buffer and is taken again.
                    if (ReleaseSnapshot(userSamples))
                    {
                        buffer.Data = null;
                    }
                }

                return;
            }

            _realSession.QueueBuffer(buffer);
        }
'''

REGISTER_OLD = '''        public override bool RegisterBuffer(AudioBuffer buffer, byte[] samples)
        {
'''
REGISTER_NEW = '''        // RewindBox (adapt_audio_output_reuse): the base reads the same bytes at the same point into a new array.
        public override bool RegisterBuffer(AudioBuffer buffer)
        {
            // Only a buffer converted without a downmix keeps its PCM16 snapshot as its Data until QueueBuffer.
            if (_userSampleFormat == _realSession.RequestedSampleFormat ||
                _userChannelCount != _realSession.RequestedChannelCount ||
                buffer.DataPointer == 0 ||
                buffer.DataSize == 0 ||
                buffer.DataSize > PooledSnapshotSizeMax)
            {
                return base.RegisterBuffer(buffer);
            }

            byte[] samples;

            lock (_reuseLock)
            {
                samples = RentSnapshot((int)buffer.DataSize);
            }

            MemoryManager.Read(buffer.DataPointer, samples);

            bool result = RegisterBuffer(buffer, samples);

            if (result && ReferenceEquals(buffer.Data, samples))
            {
                lock (_reuseLock)
                {
                    TrackSnapshot(samples);
                }
            }

            return result;
        }

        private byte[] RentSnapshot(int size)
        {
            if (size != _pooledSnapshotSize)
            {
                Array.Clear(_pooledSnapshots);
                _pooledSnapshotCount = 0;
                _pooledSnapshotSize = size;
            }

            if (_pooledSnapshotCount == 0)
            {
                return new byte[size];
            }

            byte[] snapshot = _pooledSnapshots[--_pooledSnapshotCount];

            _pooledSnapshots[_pooledSnapshotCount] = null;

            return snapshot;
        }

        private void TrackSnapshot(byte[] snapshot)
        {
            int slot = Array.IndexOf(_trackedSnapshots, null);

            if (slot < 0)
            {
                // Every slot is held: the buffer whose snapshot leaves the table keeps it, never taken again.
                slot = _trackedSnapshotCursor;
                _trackedSnapshotCursor = (slot + 1) % TrackedSnapshotCount;
            }

            _trackedSnapshots[slot] = snapshot;
        }

        private bool ReleaseSnapshot(byte[] snapshot)
        {
            if (snapshot == null)
            {
                return false;
            }

            int slot = Array.IndexOf(_trackedSnapshots, snapshot);

            if (slot < 0)
            {
                return false;
            }

            _trackedSnapshots[slot] = null;

            if (snapshot.Length == _pooledSnapshotSize && _pooledSnapshotCount < PooledSnapshotCount)
            {
                _pooledSnapshots[_pooledSnapshotCount++] = snapshot;
            }

            return true;
        }

        private void ForgetSnapshot(byte[] snapshot)
        {
            int slot = snapshot == null ? -1 : Array.IndexOf(_trackedSnapshots, snapshot);

            if (slot >= 0)
            {
                _trackedSnapshots[slot] = null;
            }
        }

        public override bool RegisterBuffer(AudioBuffer buffer, byte[] samples)
        {
'''

UNREGISTER_OLD = '''        public override void UnregisterBuffer(AudioBuffer buffer)
        {
            _realSession.UnregisterBuffer(buffer);
        }
'''
UNREGISTER_NEW = '''        public override void UnregisterBuffer(AudioBuffer buffer)
        {
            // RewindBox (adapt_audio_output_reuse): a buffer unregistered before its conversion keeps its snapshot; a
            // null buffer (a slot the device session already emptied) is passed on as before.
            lock (_reuseLock)
            {
                ForgetSnapshot(buffer?.Data);
            }

            _realSession.UnregisterBuffer(buffer);
        }
'''

DEVICE_USING_OLD = '''using System;
using System.Diagnostics;

namespace Ryujinx.Audio.Common
'''
DEVICE_USING_NEW = '''using System;
using System.Diagnostics;
using System.Runtime.CompilerServices;

namespace Ryujinx.Audio.Common
'''

FLUSH_OLD = '''            AudioBuffer[] buffersToFlush = new AudioBuffer[bufferToFlushCount];

            uint hardwareBufferIndex = _hardwareBufferIndex;

            for (int i = 0; i < buffersToFlush.Length; i++)
            {
'''
FLUSH_NEW = '''            // RewindBox (adapt_audio_output_reuse): at most 4 buffers, held on the stack instead of a new array a call.
            FlushBatch buffersToFlush = default;

            uint hardwareBufferIndex = _hardwareBufferIndex;

            for (int i = 0; i < bufferToFlushCount; i++)
            {
'''

QUEUED_OLD = '''            _hardwareBufferIndex = hardwareBufferIndex;

            for (int i = 0; i < buffersToFlush.Length; i++)
            {
                _hardwareDeviceSession.QueueBuffer(buffersToFlush[i]);
            }
        }
'''
QUEUED_NEW = '''            _hardwareBufferIndex = hardwareBufferIndex;

            for (int i = 0; i < bufferToFlushCount; i++)
            {
                _hardwareDeviceSession.QueueBuffer(buffersToFlush[i]);
            }
        }

        // RewindBox (adapt_audio_output_reuse): bufferToFlushCount is at most 4 (Math.Min with 4 above).
        [InlineArray(4)]
        private struct FlushBatch
        {
            public AudioBuffer Buffer0;
        }
'''

PAIRS = ((COMPAT, USING_OLD, USING_NEW), (COMPAT, FIELDS_OLD, FIELDS_NEW), (COMPAT, QUEUE_OLD, QUEUE_NEW),
         (COMPAT, REGISTER_OLD, REGISTER_NEW), (COMPAT, UNREGISTER_OLD, UNREGISTER_NEW),
         (DEVICE, DEVICE_USING_OLD, DEVICE_USING_NEW), (DEVICE, FLUSH_OLD, FLUSH_NEW), (DEVICE, QUEUED_OLD, QUEUED_NEW))


def apply(source):
    digests = list(BASELINE.items())  # empty when the adapter control reverses this adapter
    for name, expected in digests:
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return [source / COMPAT, source / DEVICE]
