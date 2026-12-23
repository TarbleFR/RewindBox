"""The hardware Opus service decodes with libopus 1.5.2 compiled into the Core instead of Concentus (every title).

Measured (IPA 895 capture 8df1c7cb, Hogwarts Legacy, core 866451b57; the engine's performance lines already received,
no new counter): from the eleventh window on (57 windows, 390 s of play) the process allocates 11.76 MiB/s of managed
memory; HLE.OsThread.15 allocates 1.98 MiB/s of it (17 %), more than any other guest or service thread the lines list
(MainThread 0.80, HLE.OsThread.11 0.69). That thread is the hardware Opus service (Ryujinx.Horizon HwopusMain, read
from its blocked samples' call stacks). Background gen2 collections follow every 10 to 20 s.

What the code shows (HardwareOpusDecoder.cs, HardwareOpusDecoderManager.cs; the IL of Concentus.dll 2.2.2): the service
decodes each packet straight into the guest's output span with Concentus 2.2.2, a managed port of libopus' fixed-point
decoder (OpusCodecFactory.AttemptToUseNativeLibrary is false). The allocations are the library's: for every frame it
decodes, opus_decode_frame creates an entropy decoder and short arrays, and the SILK and CELT decoding functions it
calls allocate their working arrays (silk_Decode, silk_decode_core, silk_decode_indices, silk_decode_pulses,
silk_decode_parameters, celt_decode_with_ec, quant_all_bands_decode, compute_allocation_decode, celt_synthesis and
others); a reset allocates the CELT decoder's state arrays anew.

Change (HardwareOpusDecoder.cs and Ryujinx.Library.csproj; every title that decodes Opus through the service):
- libopus 1.5.2, the reference implementation Concentus ports, is compiled from its release archive into a static
  library linked into the Core: build_core.sh fetches the archive and checks its SHA-256; the project's target compiles
  its 132 portable C files (the official CMake build's fixed-point configuration: hardening, fortify and stack
  protector on; no intrinsics, no assembly) for the link's target and adds the library to the link. OPUS_EXPORT is
  empty and the files are compiled with hidden visibility: the Core exports no opus_ symbol and imports none.
- DllImport("RewindBoxOpus") is bound at link time (DirectPInvoke): no dynamic library, no lookup at run time.
- Each decoder is created by libopus (one allocation per decoder, released by Dispose or the finalizer); decoding
  allocates nothing on the managed heap (libopus' working memory is on the stack).
- Concentus remains where the library is not linked (the first creation fails, which a Core built by build_core.sh
  cannot do) and where libopus refuses a configuration (Concentus then judges the same arguments, as before).
- Errors: libopus returns its error codes; DecodeInterleaved maps them with the switch it used for Concentus'
  exceptions, which stays for the fallback. Two differences: an empty frame count (a code 3 packet with no frame) or
  any other bad argument now returns OpusBadArg, where Concentus threw an ArgumentException that left the service; the
  output size is checked before the native call (the service already checks it before).
Unchanged: the packet header, the sample count read by Concentus' OpusPacketInfo, the size check, the reset, the
result codes, the session objects and the IPC layer.

Equivalence, checked on this host (x86-64 Linux, clang 18; the same 132 files and definitions, the same C# decoder
class bound to the library built here): bit-exact with libopus' own CMake fixed-point build of the same archive on
285,144 packets (462 configurations: SILK, CELT and hybrid, 8 to 48 kHz, mono, stereo, multistream of 2, 6 and 8
channels, resets); against an independent float decoder (the system's libopus), never more than 1 dB of SNR worse than
Concentus in any configuration (median 68.1 dB, Concentus 67.1 dB) and within 2 LSB on 99.95 % of the samples
(Concentus 92.89 %; its SILK output at 24, 16 and 12 kHz diverges); 92.3 % of the samples identical to Concentus'.
The guard paths (output too small, no frame, invalid packet) return the codes the switch maps as before. No file of
the generic set depends on a predefined architecture macro: the arm64 code is the same C, not run here.

Not measured: no iPhone has run this code; no gain is claimed and the audio is not validated on a device. To read on
a capture of an IPA with this Core: allocKiB of HLE.OsThread.15, managed allocation and collections, sound without
crackles.

Licence: libopus is under a BSD 3-clause licence (Copyright 2001-2023 Xiph.Org, Skype Limited, Octasic, Jean-Marc Valin,
Timothy B. Terriberry, CSIRO, Gregory Maxwell, Mark Borgerding, Erik de Castro Lopo, Mozilla, Amazon), with the
royalty-free patent licences its COPYING file names. That file is shipped verbatim (assets/legal/melonx/
libopus-COPYING.txt, embedded in Legal/MeloNX; dist/melonx/libopus-COPYING.txt beside the Core).

Fail closed: both files must be the ones the previous preparation leaves; the build stops when the runtime identifier
is not one of the two iOS ones, when the archive's SHA-256 differs, when a source is missing or one of the 132 objects
is not produced; build_core.sh then reads the linked library: libopus' file name present, no opus_ import, no opus_
export. Rollback: drop this adapter from prepare_embedded.py and ORDER, and the archive from build_core.sh.
"""
import hashlib

from adapt_session import once

DECODER = 'src/Ryujinx.Horizon/Sdk/Codec/Detail/HardwareOpusDecoder.cs'
PROJECT = 'src/Ryujinx.Library/Ryujinx.Library.csproj'
# The preparation of Core 6f773ef97: the decoder is upstream's, the project as the previous adapters leave it.
BASELINE = {
    DECODER: 'c47579d1df480a29806fb34faa917e14f1dc93c450710bec2435f9acc00a4f4f',
    PROJECT: 'cc4f403e25816df9168b1a9d175f6b44f19f51767990ac46012f87f15bc28886',
}

# libopus 1.5.2's portable fixed-point sources (celt_sources.mk, silk_sources.mk and opus_sources.mk: CELT_SOURCES,
# SILK_SOURCES, SILK_SOURCES_FIXED, OPUS_SOURCES and OPUS_SOURCES_FLOAT; the set libopus' CMake build compiles for a
# fixed-point library without intrinsics). No two files share a name, so each object is named after its source.
OPUS_SOURCES = {
    'celt': '''
    bands.c celt.c celt_decoder.c celt_encoder.c celt_lpc.c cwrs.c entcode.c entdec.c entenc.c kiss_fft.c
    laplace.c mathops.c mdct.c modes.c pitch.c quant_bands.c rate.c vq.c''',
    'silk': '''
    A2NLSF.c CNG.c HP_variable_cutoff.c LPC_analysis_filter.c LPC_fit.c LPC_inv_pred_gain.c LP_variable_cutoff.c
    NLSF2A.c NLSF_VQ.c NLSF_VQ_weights_laroia.c NLSF_decode.c NLSF_del_dec_quant.c NLSF_encode.c
    NLSF_stabilize.c NLSF_unpack.c NSQ.c NSQ_del_dec.c PLC.c VAD.c VQ_WMat_EC.c ana_filt_bank_1.c biquad_alt.c
    bwexpander.c bwexpander_32.c check_control_input.c code_signs.c control_SNR.c control_audio_bandwidth.c
    control_codec.c debug.c dec_API.c decode_core.c decode_frame.c decode_indices.c decode_parameters.c
    decode_pitch.c decode_pulses.c decoder_set_fs.c enc_API.c encode_indices.c encode_pulses.c gain_quant.c
    init_decoder.c init_encoder.c inner_prod_aligned.c interpolate.c lin2log.c log2lin.c pitch_est_tables.c
    process_NLSFs.c quant_LTP_gains.c resampler.c resampler_down2.c resampler_down2_3.c resampler_private_AR2.c
    resampler_private_IIR_FIR.c resampler_private_down_FIR.c resampler_private_up2_HQ.c resampler_rom.c
    shell_coder.c sigm_Q15.c sort.c stereo_LR_to_MS.c stereo_MS_to_LR.c stereo_decode_pred.c
    stereo_encode_pred.c stereo_find_predictor.c stereo_quant_pred.c sum_sqr_shift.c table_LSF_cos.c
    tables_LTP.c tables_NLSF_CB_NB_MB.c tables_NLSF_CB_WB.c tables_gain.c tables_other.c tables_pitch_lag.c
    tables_pulses_per_block.c''',
    'silk/fixed': '''
    LTP_analysis_filter_FIX.c LTP_scale_ctrl_FIX.c apply_sine_window_FIX.c autocorr_FIX.c burg_modified_FIX.c
    corrMatrix_FIX.c encode_frame_FIX.c find_LPC_FIX.c find_LTP_FIX.c find_pitch_lags_FIX.c
    find_pred_coefs_FIX.c k2a_FIX.c k2a_Q16_FIX.c noise_shape_analysis_FIX.c pitch_analysis_core_FIX.c
    process_gains_FIX.c regularize_correlations_FIX.c residual_energy16_FIX.c residual_energy_FIX.c
    schur64_FIX.c schur_FIX.c vector_ops_FIX.c warped_autocorrelation_FIX.c''',
    'src': '''
    analysis.c extensions.c mapping_matrix.c mlp.c mlp_data.c opus.c opus_decoder.c opus_encoder.c
    opus_multistream.c opus_multistream_decoder.c opus_multistream_encoder.c opus_projection_decoder.c
    opus_projection_encoder.c repacketizer.c''',
}
SOURCES = [directory + '/' + name for directory, names in OPUS_SOURCES.items() for name in names.split()]
assert len(SOURCES) == 132 and len({path.rsplit('/', 1)[1] for path in SOURCES}) == 132
# The text build_core.sh looks for in the linked library: libopus' file name as __FILE__ names it once the archive's
# directory is mapped (an assertion message of opus_decode_native, which the decoder calls).
MARKER = 'opus-1.5.2/src/opus_decoder.c'

NATIVE_BLOCK = '''        // RewindBox (adapt_native_opus): libopus 1.5.2, compiled into the Core (fixed point as Concentus, portable C) and
        // bound directly (DirectPInvoke of RewindBoxOpus), decodes the packets in place of Concentus' managed port of it,
        // which allocates an entropy decoder and its working arrays for every frame. Concentus remains where the library
        // is not linked (the first call fails) and for a configuration libopus refuses. Errors are returned as libopus
        // codes, which DecodeInterleaved maps as it maps Concentus' exceptions.
        private sealed class NativeDecoder : IDecoder
        {
            private const string Library = "RewindBoxOpus";
            private const int OpusResetState = 4028;

            private static volatile bool _unavailable;

            private readonly bool _multiStream;
            private nint _state;

            public int SampleRate { get; }
            public int ChannelsCount { get; }

            private NativeDecoder(nint state, bool multiStream, int sampleRate, int channelsCount)
            {
                _state = state;
                _multiStream = multiStream;
                SampleRate = sampleRate;
                ChannelsCount = channelsCount;
            }

            public static IDecoder TryCreate(int sampleRate, int channelsCount)
            {
                return TryCreate(sampleRate, channelsCount, multiStream: false, 0, 0, null);
            }

            public static IDecoder TryCreate(int sampleRate, int channelsCount, int streams, int coupledStreams, byte[] mapping)
            {
                if (mapping == null || mapping.Length < channelsCount)
                {
                    return null;
                }

                return TryCreate(sampleRate, channelsCount, multiStream: true, streams, coupledStreams, mapping);
            }

            private static NativeDecoder TryCreate(int sampleRate, int channelsCount, bool multiStream, int streams, int coupledStreams, byte[] mapping)
            {
                if (_unavailable)
                {
                    return null;
                }

                nint state;
                int error;

                try
                {
                    state = multiStream
                        ? opus_multistream_decoder_create(sampleRate, channelsCount, streams, coupledStreams, mapping, out error)
                        : opus_decoder_create(sampleRate, channelsCount, out error);
                }
                catch (Exception e) when (e is DllNotFoundException or EntryPointNotFoundException)
                {
                    _unavailable = true;

                    return null;
                }

                if (state == 0)
                {
                    return null;
                }

                if (error != OpusError.OPUS_OK)
                {
                    Destroy(state, multiStream);

                    return null;
                }

                return new NativeDecoder(state, multiStream, sampleRate, channelsCount);
            }

            public int Decode(ReadOnlySpan<byte> inData, Span<short> outPcm, int frameSize)
            {
                if (frameSize <= 0)
                {
                    return OpusError.OPUS_BAD_ARG;
                }

                // libopus writes up to frameSize samples per channel and does not know the span's length.
                if ((long)frameSize * ChannelsCount > outPcm.Length)
                {
                    return OpusError.OPUS_BUFFER_TOO_SMALL;
                }

                nint state = _state;

                ObjectDisposedException.ThrowIf(state == 0, this);

                int result = _multiStream
                    ? opus_multistream_decode(state, ref MemoryMarshal.GetReference(inData), inData.Length, ref MemoryMarshal.GetReference(outPcm), frameSize, 0)
                    : opus_decode(state, ref MemoryMarshal.GetReference(inData), inData.Length, ref MemoryMarshal.GetReference(outPcm), frameSize, 0);

                // The finalizer must not release the state during the call.
                GC.KeepAlive(this);

                return result;
            }

            public void ResetState()
            {
                nint state = _state;

                ObjectDisposedException.ThrowIf(state == 0, this);

                // OPUS_RESET_STATE takes no argument: only the two named arguments are passed.
                _ = _multiStream ? opus_multistream_decoder_ctl(state, OpusResetState) : opus_decoder_ctl(state, OpusResetState);

                GC.KeepAlive(this);
            }

            ~NativeDecoder()
            {
                Release();
            }

            public void Dispose()
            {
                Release();
                GC.SuppressFinalize(this);
            }

            private void Release()
            {
                nint state = System.Threading.Interlocked.Exchange(ref _state, 0);

                if (state != 0)
                {
                    Destroy(state, _multiStream);
                }
            }

            private static void Destroy(nint state, bool multiStream)
            {
                if (multiStream)
                {
                    opus_multistream_decoder_destroy(state);
                }
                else
                {
                    opus_decoder_destroy(state);
                }
            }

            [DllImport(Library)]
            private static extern nint opus_decoder_create(int fs, int channels, out int error);

            [DllImport(Library)]
            private static extern int opus_decode(nint st, ref byte data, int len, ref short pcm, int frameSize, int decodeFec);

            [DllImport(Library)]
            private static extern int opus_decoder_ctl(nint st, int request);

            [DllImport(Library)]
            private static extern void opus_decoder_destroy(nint st);

            [DllImport(Library)]
            private static extern nint opus_multistream_decoder_create(int fs, int channels, int streams, int coupledStreams, byte[] mapping, out int error);

            [DllImport(Library)]
            private static extern int opus_multistream_decode(nint st, ref byte data, int len, ref short pcm, int frameSize, int decodeFec);

            [DllImport(Library)]
            private static extern int opus_multistream_decoder_ctl(nint st, int request);

            [DllImport(Library)]
            private static extern void opus_multistream_decoder_destroy(nint st);
        }
'''

FIELDS_OLD = '''        private readonly IDecoder _decoder;
        private int _workBufferHandle;
'''
FIELDS_NEW = NATIVE_BLOCK + '\n' + FIELDS_OLD

SINGLE_OLD = '''            _decoder = new Decoder(sampleRate, channelsCount);
'''
SINGLE_NEW = '''            // RewindBox (adapt_native_opus): libopus when the Core links it and accepts the configuration, Concentus otherwise.
            _decoder = NativeDecoder.TryCreate(sampleRate, channelsCount) ?? new Decoder(sampleRate, channelsCount);
'''

MULTI_OLD = '''            _decoder = new MultiSampleDecoder(sampleRate, channelsCount, streams, coupledStreams, mapping);
'''
MULTI_NEW = '''            // RewindBox (adapt_native_opus): libopus when the Core links it and accepts the configuration, Concentus otherwise.
            _decoder = NativeDecoder.TryCreate(sampleRate, channelsCount, streams, coupledStreams, mapping) ??
                new MultiSampleDecoder(sampleRate, channelsCount, streams, coupledStreams, mapping);
'''

DECODE_OLD = '''                try
                {
                    outSamples = decoder.Decode(opusData, outPcmData, numSamples);
                    outConsumed = (int)totalSize;
                }
                catch (OpusException e)
                {
                    switch (e.OpusErrorCode)
                    {
                        case OpusError.OPUS_BUFFER_TOO_SMALL:
                            return CodecResult.InvalidLength;
                        case OpusError.OPUS_BAD_ARG:
                            return CodecResult.OpusBadArg;
                        case OpusError.OPUS_INVALID_PACKET:
                            return CodecResult.OpusInvalidPacket;
                        default:
                            return CodecResult.InvalidLength;
                    }
                }
'''
DECODE_NEW = '''                // RewindBox (adapt_native_opus): the native decoder returns libopus' error code where Concentus throws it; the
                // same switch maps both.
                int errorCode;

                try
                {
                    outSamples = decoder.Decode(opusData, outPcmData, numSamples);

                    if (outSamples >= 0)
                    {
                        outConsumed = (int)totalSize;

                        return Result.Success;
                    }

                    errorCode = outSamples;
                    outSamples = 0;
                }
                catch (OpusException e)
                {
                    errorCode = e.OpusErrorCode;
                }

                switch (errorCode)
                {
                    case OpusError.OPUS_BUFFER_TOO_SMALL:
                        return CodecResult.InvalidLength;
                    case OpusError.OPUS_BAD_ARG:
                        return CodecResult.OpusBadArg;
                    case OpusError.OPUS_INVALID_PACKET:
                        return CodecResult.OpusInvalidPacket;
                    default:
                        return CodecResult.InvalidLength;
                }
'''

DECODER_PAIRS = (
    (FIELDS_OLD, FIELDS_NEW),
    (SINGLE_OLD, SINGLE_NEW),
    (MULTI_OLD, MULTI_NEW),
    (DECODE_OLD, DECODE_NEW),
)

SOURCE_ITEMS = ''.join('      <_RewindBoxOpusSource Include="$(_RewindBoxOpusRoot)/' + path + '" />\n' for path in SOURCES)
TARGET = '''

  <!-- RewindBox (adapt_native_opus): libopus 1.5.2, the reference Opus decoder, compiled from its release archive into a
       static library linked into the Core (build_core.sh fetches the archive, checks its SHA-256 and names its directory
       in REWINDBOX_OPUS_ROOT). Fixed point, the definitions of libopus' own CMake build, portable C only (no intrinsics,
       no assembly), every symbol hidden (OPUS_EXPORT empty): the Core neither exports nor imports an opus_ symbol.
       HardwareOpusDecoder's DllImport("RewindBoxOpus") is bound at link time (DirectPInvoke); fail closed otherwise. -->
  <ItemGroup Condition=" '$(RuntimeIdentifier)' == 'ios-arm64' or '$(RuntimeIdentifier)' == 'iossimulator-arm64' ">
    <DirectPInvoke Include="RewindBoxOpus" />
  </ItemGroup>
  <Target Name="RewindBoxNativeOpus" BeforeTargets="LinkNative" DependsOnTargets="SetupOSSpecificProps">
    <Error Condition=" '$(RuntimeIdentifier)' != 'ios-arm64' and '$(RuntimeIdentifier)' != 'iossimulator-arm64' " Text="RewindBox native Opus: no reviewed target for RuntimeIdentifier '$(RuntimeIdentifier)'." />
    <Error Condition=" '$(REWINDBOX_OPUS_ROOT)' == '' or !Exists('$(REWINDBOX_OPUS_ROOT)/include/opus.h') " Text="RewindBox native Opus: REWINDBOX_OPUS_ROOT does not name the libopus 1.5.2 sources ('$(REWINDBOX_OPUS_ROOT)')." />
    <Error Condition=" '$(TargetTriple)' == '' " Text="RewindBox native Opus: the link has no target triple." />
    <Error Condition=" '$(CppLinker)' == '' " Text="RewindBox native Opus: the link has no compiler driver." />
    <PropertyGroup>
      <_RewindBoxOpusRoot>$([System.IO.Path]::GetFullPath('$(REWINDBOX_OPUS_ROOT)').TrimEnd('/'))</_RewindBoxOpusRoot>
      <_RewindBoxOpusObjects>$([MSBuild]::NormalizeDirectory('$(MSBuildProjectDirectory)', '$(IntermediateOutputPath)', 'RewindBoxOpus'))</_RewindBoxOpusObjects>
      <_RewindBoxOpusLibrary>$([MSBuild]::NormalizePath('$(MSBuildProjectDirectory)', '$(IntermediateOutputPath)', 'libRewindBoxOpus.a'))</_RewindBoxOpusLibrary>
      <!-- The link's SDK (SetupOSSpecificProps): without it the driver takes the host's SDK for an iOS target. -->
      <_RewindBoxOpusSysRoot Condition=" '$(SysRoot)' != '' ">-isysroot &quot;$(SysRoot)&quot; </_RewindBoxOpusSysRoot>
      <!-- libopus' CMake build of a fixed-point library (hardening, fortify and stack protector on, as by default), without
           -fPIC (always on for this target), with OPUS_EXPORT empty; __FILE__ starts at the archive's directory. -->
      <_RewindBoxOpusFlags>-O3 -std=gnu99 -fvisibility=hidden -fstack-protector-strong -DOPUS_EXPORT= -DDISABLE_DEBUG_FLOAT -DENABLE_HARDENING -DFIXED_POINT=1 -DHAVE_ALLOCA_H -DHAVE_LRINT -DHAVE_LRINTF -DNDEBUG -DOPUS_BUILD -DVAR_ARRAYS -D_FORTIFY_SOURCE=2 -DPACKAGE_VERSION=&apos;&quot;1.5.2&quot;&apos; -I&quot;$(_RewindBoxOpusRoot)/include&quot; -I&quot;$(_RewindBoxOpusRoot)/celt&quot; -I&quot;$(_RewindBoxOpusRoot)/silk&quot; -I&quot;$(_RewindBoxOpusRoot)/silk/fixed&quot; -I&quot;$(_RewindBoxOpusRoot)&quot; -fmacro-prefix-map=&quot;$(_RewindBoxOpusRoot)/=opus-1.5.2/&quot;</_RewindBoxOpusFlags>
    </PropertyGroup>
    <ItemGroup>
''' + SOURCE_ITEMS + '''    </ItemGroup>
    <Error Condition=" !Exists('%(_RewindBoxOpusSource.Identity)') " Text="RewindBox native Opus: the source is missing: %(_RewindBoxOpusSource.Identity)" />
    <RemoveDir Directories="$(_RewindBoxOpusObjects)" />
    <MakeDir Directories="$(_RewindBoxOpusObjects)" />
    <Delete Files="$(_RewindBoxOpusLibrary)" />
    <Exec Command="&quot;$(CppLinker)&quot; --target=$(TargetTriple) $(_RewindBoxOpusSysRoot)$(_RewindBoxOpusFlags) -c &quot;%(_RewindBoxOpusSource.Identity)&quot; -o &quot;$(_RewindBoxOpusObjects)%(_RewindBoxOpusSource.Filename).o&quot;" />
    <ItemGroup>
      <_RewindBoxOpusObject Include="$(_RewindBoxOpusObjects)*.o" />
    </ItemGroup>
    <Error Condition=" '@(_RewindBoxOpusObject->Count())' != '132' " Text="RewindBox native Opus: @(_RewindBoxOpusObject->Count()) objects were produced instead of 132." />
    <Exec Command="xcrun libtool -static -no_warning_for_no_symbols -o &quot;$(_RewindBoxOpusLibrary)&quot; @(_RewindBoxOpusObject->'&quot;%(FullPath)&quot;', ' ')" />
    <Error Condition=" !Exists('$(_RewindBoxOpusLibrary)') " Text="RewindBox native Opus: the library was not produced: $(_RewindBoxOpusLibrary)" />
    <ItemGroup>
      <LinkerArg Include="&quot;$(_RewindBoxOpusLibrary)&quot;" />
    </ItemGroup>
    <Message Importance="high" Text="RewindBox native Opus: linking $(_RewindBoxOpusLibrary) (libopus 1.5.2, fixed point, portable C, 132 objects, $(TargetTriple)); RewindBoxOpus is bound directly." />
  </Target>
</Project>'''
# The project's last lines: the end of adapt_runtime_yield's target.
TAIL = '''  </Target>
</Project>'''


def apply(source):
    digests = list(BASELINE.items())  # empty when the adapter control reverses this adapter
    for name, expected in digests:
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for old, new in DECODER_PAIRS:
        once(source / DECODER, old, new)
    once(source / PROJECT, TAIL, TAIL[:-len('</Project>')].rstrip('\n') + TARGET)
    return [source / DECODER, source / PROJECT]
