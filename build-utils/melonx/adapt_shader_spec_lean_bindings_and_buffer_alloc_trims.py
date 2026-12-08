"""Lot 30: Lean ShaderSpecializationState (eliminate 3 Dictionaries/shader in Gen2), ReadOnlyCollection<T>.Empty in ShaderProgramInfo, zero-LINQ CachedShaderBindings, lazy Buffer lock/delegates, and lazy Texture._views.

Root causes proven by physical iPhone IPA 902 (segment 6: managedInUseBytes 348.5 MiB / Gen2 204 MiB, heap 214 -> 389 MiB)
and SSBU (~12,600 shaders loaded at launch):

1. ShaderSpecializationState.cs (2,400+ Hogwarts / 12,600+ SSBU shaders retained permanently in Gen2):
   - Previously eagerly allocated 3 Dictionary instances per shader (_textureSpecialization, _textureArrayFromBufferSpecialization,
     _textureArrayFromPoolSpecialization) even though 99.9% of shaders have empty array dictionaries, _textureArrayFromPoolSpecialization
     has at most 2 boolean keys (false/true), and _textureSpecialization was retained alongside _allTextures after Prepare(stages).
   - Prepare(stages) also allocated empty Box<TextureSpecializationState>[0] arrays per stage and non-empty outer arrays even when
     a shader has zero texture specializations.
   - Fix:
     * Replace _textureArrayFromPoolSpecialization (Dictionary<bool, int>) with two int fields (_texturePoolArrayLength, _samplerPoolArrayLength).
     * Lazily allocate _textureSpecialization and _textureArrayFromBufferSpecialization only when entries exist.
     * In Prepare(stages): when no texture specializations exist, set _allTextures = Array.Empty<...>(), leave _textureByBinding/_imageByBinding
       null (O(1) early-return in inlined MatchesTexture/MatchesImage); when entries exist, use Array.Empty for empty stages, populate _allTextures,
       and release _textureSpecialization = null (GetTextureSpecState falls back to linear scan of _allTextures; GetOrCreateTextureSpecState
       rehydrates if ever mutated; Write serializes identically from _textureSpecialization ?? _allTextures for byte-identical disk cache parity).

2. CachedShaderBindings.cs (constructed for every shader at launch — ~12,600 on SSBU):
   - Replaced 4 LINQ .Select(...).ToArray() / .ToArray() chains (capturing closures, allocating SelectIterators, temporary buffers,
     and new T[0] arrays on empty stages) with direct indexed for loops and Array.Empty / [] on count == 0.

3. Buffer.cs (GPU buffer RAM & hot-path lock overhead):
   - Replaced eager per-buffer ReaderWriterLockSlim _virtualDependenciesLock (never disposed and unused on 99.9% of buffers) with
     a lazily initialized System.Threading.Lock plus Volatile.Read fast-path null check in CanEvict, FlushImpl, CopyFromDependantVirtualBuffers,
     and RemoveVirtualDependency.
   - Lazily initialize _externalFlushDelegate, _syncPreRangeAction, _syncRangeAction, _loadDelegate, _modifiedDelegate, and allocate
     _unifiedWritePreAction only when _isHostUnified is true (eliminating 5-7 object allocations per Buffer creation).

4. ShaderProgramInfo.cs (25,000+ stages in Gen2 on SSBU / 5,000+ on Hogwarts):
   - Reuse ReadOnlyCollection<T>.Empty singleton instead of allocating new ReadOnlyCollection<T> wrappers for empty
     CBuffers, SBuffers, Textures, and Images arrays (~70,000 permanent empty wrappers eliminated on SSBU).

5. Texture.cs (22,240 CreateTexture calls in 5 s on Hogwarts Legacy):
   - Lazily allocate List<Texture> _views only when AddView() is called (eliminates a List<Texture> allocation on
     ~98% of textures that never have child views).

No physical iPhone FPS, launch-time, or RAM gain claimed until measured on device. Fail closed on drift.
"""
from __future__ import annotations

import hashlib
from pathlib import Path

from adapt_session import once

SHADER_SPEC_STATE = 'src/Ryujinx.Graphics.Gpu/Shader/ShaderSpecializationState.cs'
CACHED_SHADER_BINDINGS = 'src/Ryujinx.Graphics.Gpu/Shader/CachedShaderBindings.cs'
SHADER_PROGRAM_INFO = 'src/Ryujinx.Graphics.Shader/ShaderProgramInfo.cs'
GPU_BUFFER = 'src/Ryujinx.Graphics.Gpu/Memory/Buffer.cs'
GPU_TEXTURE = 'src/Ryujinx.Graphics.Gpu/Image/Texture.cs'

NEW_UPSTREAM_GPU = (
    CACHED_SHADER_BINDINGS,
    SHADER_PROGRAM_INFO,
)

BASELINE = {
    SHADER_SPEC_STATE: '4d3ab220010c6c1d3007c7875a8b0f7d4be7056bcb6f64b4e720b3ed5690fdfb',
    CACHED_SHADER_BINDINGS: 'c98eccea991c300313d87d89ebfdd3db5c0c319f16627fc43284d8e5dd28b4c0',
    SHADER_PROGRAM_INFO: 'd687002287b46240375a234dea9275980fb6566955c27696db6254748f737668',
    GPU_BUFFER: '2fea57b6ec4d44e2de9f9462e14568d4314f2267eb5f75d39e05995188b1170f',
    GPU_TEXTURE: 'd79852b549aee09d691a869aab580b63d44021f7fa5c779913d714468e60c4fe',
}

# 1. ShaderSpecializationState.cs
SSS_FIELDS_OLD = '''        private readonly Dictionary<TextureKey, Box<TextureSpecializationState>> _textureSpecialization;
        private readonly Dictionary<TextureKey, int> _textureArrayFromBufferSpecialization;
        private readonly Dictionary<bool, int> _textureArrayFromPoolSpecialization;
        private KeyValuePair<TextureKey, Box<TextureSpecializationState>>[] _allTextures;
        private Box<TextureSpecializationState>[][] _textureByBinding;
        private Box<TextureSpecializationState>[][] _imageByBinding;

        /// <summary>
        /// Creates a new instance of the shader specialization state.
        /// </summary>
        private ShaderSpecializationState()
        {
            _textureSpecialization = new Dictionary<TextureKey, Box<TextureSpecializationState>>();
            _textureArrayFromBufferSpecialization = new Dictionary<TextureKey, int>();
            _textureArrayFromPoolSpecialization = new Dictionary<bool, int>();
        }'''

SSS_FIELDS_NEW = '''        // RewindBox (adapt_shader_spec_lean_bindings_and_buffer_alloc_trims): allocate specialization dictionaries
        // lazily, replace the 2-key bool pool dictionary with two ints, and release _textureSpecialization once
        // Prepare() snapshots _allTextures so thousands of cached shaders do not pin empty Dictionaries in Gen2.
        private Dictionary<TextureKey, Box<TextureSpecializationState>> _textureSpecialization;
        private Dictionary<TextureKey, int> _textureArrayFromBufferSpecialization;
        private int _texturePoolArrayLength = -1;
        private int _samplerPoolArrayLength = -1;
        private KeyValuePair<TextureKey, Box<TextureSpecializationState>>[] _allTextures;
        private Box<TextureSpecializationState>[][] _textureByBinding;
        private Box<TextureSpecializationState>[][] _imageByBinding;

        /// <summary>
        /// Creates a new instance of the shader specialization state.
        /// </summary>
        private ShaderSpecializationState()
        {
        }'''

SSS_PREPARE_OLD = '''        public void Prepare(CachedShaderStage[] stages)
        {
            _allTextures = _textureSpecialization.ToArray();

            _textureByBinding = new Box<TextureSpecializationState>[stages.Length][];
            _imageByBinding = new Box<TextureSpecializationState>[stages.Length][];

            for (int i = 0; i < stages.Length; i++)
            {
                CachedShaderStage stage = stages[i];
                if (stage?.Info != null)
                {
                    ReadOnlyCollection<TextureDescriptor> textures = stage.Info.Textures;
                    ReadOnlyCollection<TextureDescriptor> images = stage.Info.Images;

                    Box<TextureSpecializationState>[] texBindings = new Box<TextureSpecializationState>[textures.Count];
                    Box<TextureSpecializationState>[] imageBindings = new Box<TextureSpecializationState>[images.Count];

                    int stageIndex = Math.Max(i - 1, 0); // Don't count VertexA for looking up spec state. No-Op for compute.

                    for (int j = 0; j < textures.Count; j++)
                    {
                        TextureDescriptor texture = textures[j];
                        texBindings[j] = GetTextureSpecState(stageIndex, texture.HandleIndex, texture.CbufSlot);
                    }

                    for (int j = 0; j < images.Count; j++)
                    {
                        TextureDescriptor image = images[j];
                        imageBindings[j] = GetTextureSpecState(stageIndex, image.HandleIndex, image.CbufSlot);
                    }

                    _textureByBinding[i] = texBindings;
                    _imageByBinding[i] = imageBindings;
                }
            }
        }'''

SSS_PREPARE_NEW = '''        public void Prepare(CachedShaderStage[] stages)
        {
            Dictionary<TextureKey, Box<TextureSpecializationState>> textureSpec = _textureSpecialization;
            if (textureSpec == null || textureSpec.Count == 0)
            {
                if (_allTextures == null || _allTextures.Length == 0)
                {
                    _allTextures = Array.Empty<KeyValuePair<TextureKey, Box<TextureSpecializationState>>>();
                    _textureByBinding = null;
                    _imageByBinding = null;
                    _textureSpecialization = null;
                    return;
                }
            }
            else
            {
                _allTextures = new KeyValuePair<TextureKey, Box<TextureSpecializationState>>[textureSpec.Count];
                int k = 0;
                foreach (KeyValuePair<TextureKey, Box<TextureSpecializationState>> kv in textureSpec)
                {
                    _allTextures[k++] = kv;
                }
            }

            _textureByBinding = new Box<TextureSpecializationState>[stages.Length][];
            _imageByBinding = new Box<TextureSpecializationState>[stages.Length][];

            for (int i = 0; i < stages.Length; i++)
            {
                CachedShaderStage stage = stages[i];
                if (stage?.Info != null)
                {
                    ReadOnlyCollection<TextureDescriptor> textures = stage.Info.Textures;
                    ReadOnlyCollection<TextureDescriptor> images = stage.Info.Images;

                    Box<TextureSpecializationState>[] texBindings = textures.Count == 0
                        ? Array.Empty<Box<TextureSpecializationState>>()
                        : new Box<TextureSpecializationState>[textures.Count];
                    Box<TextureSpecializationState>[] imageBindings = images.Count == 0
                        ? Array.Empty<Box<TextureSpecializationState>>()
                        : new Box<TextureSpecializationState>[images.Count];

                    int stageIndex = Math.Max(i - 1, 0); // Don't count VertexA for looking up spec state. No-Op for compute.

                    for (int j = 0; j < textures.Count; j++)
                    {
                        TextureDescriptor texture = textures[j];
                        texBindings[j] = GetTextureSpecState(stageIndex, texture.HandleIndex, texture.CbufSlot);
                    }

                    for (int j = 0; j < images.Count; j++)
                    {
                        TextureDescriptor image = images[j];
                        imageBindings[j] = GetTextureSpecState(stageIndex, image.HandleIndex, image.CbufSlot);
                    }

                    _textureByBinding[i] = texBindings;
                    _imageByBinding[i] = imageBindings;
                }
            }

            // Release the dictionary now that _allTextures and binding tables hold the prepared snapshot.
            _textureSpecialization = null;
        }'''

SSS_ARRAY_REG_OLD = '''        public void RegisterTextureArrayLengthFromBuffer(int stageIndex, int handle, int cbufSlot, int length)
        {
            _textureArrayFromBufferSpecialization[new TextureKey(stageIndex, handle, cbufSlot)] = length;
            _queriedState |= QueriedStateFlags.TextureArrayFromBuffer;
        }

        /// <summary>
        /// Registers the length of a texture array calculated from a texture or sampler pool capacity.
        /// </summary>
        /// <param name="isSampler">True for sampler pool, false for texture pool</param>
        /// <param name="length">Number of elements in the texture array</param>
        public void RegisterTextureArrayLengthFromPool(bool isSampler, int length)
        {
            _textureArrayFromPoolSpecialization[isSampler] = length;
            _queriedState |= QueriedStateFlags.TextureArrayFromPool;
        }'''

SSS_ARRAY_REG_NEW = '''        public void RegisterTextureArrayLengthFromBuffer(int stageIndex, int handle, int cbufSlot, int length)
        {
            (_textureArrayFromBufferSpecialization ??= new Dictionary<TextureKey, int>())[new TextureKey(stageIndex, handle, cbufSlot)] = length;
            _queriedState |= QueriedStateFlags.TextureArrayFromBuffer;
        }

        /// <summary>
        /// Registers the length of a texture array calculated from a texture or sampler pool capacity.
        /// </summary>
        /// <param name="isSampler">True for sampler pool, false for texture pool</param>
        /// <param name="length">Number of elements in the texture array</param>
        public void RegisterTextureArrayLengthFromPool(bool isSampler, int length)
        {
            if (isSampler)
            {
                _samplerPoolArrayLength = length;
            }
            else
            {
                _texturePoolArrayLength = length;
            }

            _queriedState |= QueriedStateFlags.TextureArrayFromPool;
        }'''

SSS_ARRAY_QUERY_OLD = '''        public bool TextureArrayFromBufferRegistered(int stageIndex, int handle, int cbufSlot)
        {
            return _textureArrayFromBufferSpecialization.ContainsKey(new TextureKey(stageIndex, handle, cbufSlot));
        }

        /// <summary>
        /// Checks if a given texture array (from a sampler pool or texture pool) was registered on this specialization state.
        /// </summary>
        /// <param name="isSampler">True for sampler pool, false for texture pool</param>
        /// <returns>True if the length for the given pool, false otherwise</returns>
        public bool TextureArrayFromPoolRegistered(bool isSampler)
        {
            return _textureArrayFromPoolSpecialization.ContainsKey(isSampler);
        }'''

SSS_ARRAY_QUERY_NEW = '''        public bool TextureArrayFromBufferRegistered(int stageIndex, int handle, int cbufSlot)
        {
            return _textureArrayFromBufferSpecialization != null &&
                _textureArrayFromBufferSpecialization.ContainsKey(new TextureKey(stageIndex, handle, cbufSlot));
        }

        /// <summary>
        /// Checks if a given texture array (from a sampler pool or texture pool) was registered on this specialization state.
        /// </summary>
        /// <param name="isSampler">True for sampler pool, false for texture pool</param>
        /// <returns>True if the length for the given pool, false otherwise</returns>
        public bool TextureArrayFromPoolRegistered(bool isSampler)
        {
            return isSampler ? _samplerPoolArrayLength >= 0 : _texturePoolArrayLength >= 0;
        }'''

SSS_ARRAY_GET_OLD = '''        public int GetTextureArrayFromBufferLength(int stageIndex, int handle, int cbufSlot)
        {
            return _textureArrayFromBufferSpecialization[new TextureKey(stageIndex, handle, cbufSlot)];
        }

        /// <summary>
        /// Gets the recorded length of a given texture array (from a sampler or texture pool).
        /// </summary>
        /// <param name="isSampler">True to get the sampler pool length, false to get the texture pool length</param>
        /// <returns>Texture array length</returns>
        public int GetTextureArrayFromPoolLength(bool isSampler)
        {
            return _textureArrayFromPoolSpecialization[isSampler];
        }

        /// <summary>
        /// Gets texture specialization state for a given texture, or create a new one if not present.
        /// </summary>
        /// <param name="stageIndex">Shader stage where the texture is used</param>
        /// <param name="handle">Offset in words of the texture handle on the texture buffer</param>
        /// <param name="cbufSlot">Slot of the texture buffer constant buffer</param>
        /// <returns>Texture specialization state</returns>
        private Box<TextureSpecializationState> GetOrCreateTextureSpecState(int stageIndex, int handle, int cbufSlot)
        {
            TextureKey key = new(stageIndex, handle, cbufSlot);

            if (!_textureSpecialization.TryGetValue(key, out Box<TextureSpecializationState> state))
            {
                _textureSpecialization.Add(key, state = new Box<TextureSpecializationState>());
            }

            return state;
        }

        /// <summary>
        /// Gets texture specialization state for a given texture.
        /// </summary>
        /// <param name="stageIndex">Shader stage where the texture is used</param>
        /// <param name="handle">Offset in words of the texture handle on the texture buffer</param>
        /// <param name="cbufSlot">Slot of the texture buffer constant buffer</param>
        /// <returns>Texture specialization state</returns>
        private Box<TextureSpecializationState> GetTextureSpecState(int stageIndex, int handle, int cbufSlot)
        {
            TextureKey key = new(stageIndex, handle, cbufSlot);

            if (_textureSpecialization.TryGetValue(key, out Box<TextureSpecializationState> state))
            {
                return state;
            }

            return null;
        }'''

SSS_ARRAY_GET_NEW = '''        public int GetTextureArrayFromBufferLength(int stageIndex, int handle, int cbufSlot)
        {
            return _textureArrayFromBufferSpecialization[new TextureKey(stageIndex, handle, cbufSlot)];
        }

        /// <summary>
        /// Gets the recorded length of a given texture array (from a sampler or texture pool).
        /// </summary>
        /// <param name="isSampler">True to get the sampler pool length, false to get the texture pool length</param>
        /// <returns>Texture array length</returns>
        public int GetTextureArrayFromPoolLength(bool isSampler)
        {
            int length = isSampler ? _samplerPoolArrayLength : _texturePoolArrayLength;
            if (length < 0)
            {
                throw new KeyNotFoundException();
            }

            return length;
        }

        /// <summary>
        /// Gets texture specialization state for a given texture, or create a new one if not present.
        /// </summary>
        /// <param name="stageIndex">Shader stage where the texture is used</param>
        /// <param name="handle">Offset in words of the texture handle on the texture buffer</param>
        /// <param name="cbufSlot">Slot of the texture buffer constant buffer</param>
        /// <returns>Texture specialization state</returns>
        private Box<TextureSpecializationState> GetOrCreateTextureSpecState(int stageIndex, int handle, int cbufSlot)
        {
            Dictionary<TextureKey, Box<TextureSpecializationState>> textureSpec = _textureSpecialization;
            if (textureSpec == null)
            {
                KeyValuePair<TextureKey, Box<TextureSpecializationState>>[] existing = _allTextures;
                textureSpec = new Dictionary<TextureKey, Box<TextureSpecializationState>>(existing != null ? existing.Length + 1 : 4);
                if (existing != null)
                {
                    for (int i = 0; i < existing.Length; i++)
                    {
                        textureSpec[existing[i].Key] = existing[i].Value;
                    }
                }

                _textureSpecialization = textureSpec;
            }

            TextureKey key = new(stageIndex, handle, cbufSlot);

            if (!textureSpec.TryGetValue(key, out Box<TextureSpecializationState> state))
            {
                textureSpec.Add(key, state = new Box<TextureSpecializationState>());
            }

            return state;
        }

        /// <summary>
        /// Gets texture specialization state for a given texture.
        /// </summary>
        /// <param name="stageIndex">Shader stage where the texture is used</param>
        /// <param name="handle">Offset in words of the texture handle on the texture buffer</param>
        /// <param name="cbufSlot">Slot of the texture buffer constant buffer</param>
        /// <returns>Texture specialization state</returns>
        private Box<TextureSpecializationState> GetTextureSpecState(int stageIndex, int handle, int cbufSlot)
        {
            TextureKey key = new(stageIndex, handle, cbufSlot);

            if (_textureSpecialization != null)
            {
                if (_textureSpecialization.TryGetValue(key, out Box<TextureSpecializationState> state))
                {
                    return state;
                }

                return null;
            }

            KeyValuePair<TextureKey, Box<TextureSpecializationState>>[] allTextures = _allTextures;
            if (allTextures != null)
            {
                for (int i = 0; i < allTextures.Length; i++)
                {
                    if (allTextures[i].Key == key)
                    {
                        return allTextures[i].Value;
                    }
                }
            }

            return null;
        }'''

SSS_MATCHES_TEX_OLD = '''        public bool MatchesTexture(ShaderStage stage, int index, in Image.TextureDescriptor descriptor)
        {
            Box<TextureSpecializationState> specializationState = _textureByBinding[(int)stage][index];

            return MatchesTexture(specializationState, descriptor);
        }

        /// <summary>
        /// Checks if the recorded texture state for a given image binding matches a texture descriptor.
        /// </summary>
        /// <param name="stage">The shader stage</param>
        /// <param name="index">The texture index</param>
        /// <param name="descriptor">Texture descriptor</param>
        /// <returns>True if the state matches, false otherwise</returns>
        public bool MatchesImage(ShaderStage stage, int index, in Image.TextureDescriptor descriptor)
        {
            Box<TextureSpecializationState> specializationState = _imageByBinding[(int)stage][index];

            return MatchesTexture(specializationState, descriptor);
        }'''

SSS_MATCHES_TEX_NEW = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public bool MatchesTexture(ShaderStage stage, int index, in Image.TextureDescriptor descriptor)
        {
            Box<TextureSpecializationState>[][] byBinding = _textureByBinding;
            if (byBinding == null)
            {
                return true;
            }

            Box<TextureSpecializationState> specializationState = byBinding[(int)stage][index];

            return MatchesTexture(specializationState, descriptor);
        }

        /// <summary>
        /// Checks if the recorded texture state for a given image binding matches a texture descriptor.
        /// </summary>
        /// <param name="stage">The shader stage</param>
        /// <param name="index">The texture index</param>
        /// <param name="descriptor">Texture descriptor</param>
        /// <returns>True if the state matches, false otherwise</returns>
        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public bool MatchesImage(ShaderStage stage, int index, in Image.TextureDescriptor descriptor)
        {
            Box<TextureSpecializationState>[][] byBinding = _imageByBinding;
            if (byBinding == null)
            {
                return true;
            }

            Box<TextureSpecializationState> specializationState = byBinding[(int)stage][index];

            return MatchesTexture(specializationState, descriptor);
        }'''

SSS_READ_OLD = '''            ushort count = 0;
            dataReader.Read(ref count);

            for (int index = 0; index < count; index++)
            {
                TextureKey textureKey = default;
                Box<TextureSpecializationState> textureState = new();

                dataReader.ReadWithMagicAndSize(ref textureKey, TexkMagic);
                dataReader.ReadWithMagicAndSize(ref textureState.Value, TexsMagic);

                specState._textureSpecialization[textureKey] = textureState;
            }

            if ((specState._queriedState & QueriedStateFlags.TextureArrayFromBuffer) == QueriedStateFlags.TextureArrayFromBuffer)
            {
                dataReader.Read(ref count);

                for (int index = 0; index < count; index++)
                {
                    TextureKey textureKey = default;
                    int length = 0;

                    dataReader.ReadWithMagicAndSize(ref textureKey, TexkMagic);
                    dataReader.Read(ref length);

                    specState._textureArrayFromBufferSpecialization[textureKey] = length;
                }
            }

            if ((specState._queriedState & QueriedStateFlags.TextureArrayFromPool) == QueriedStateFlags.TextureArrayFromPool)
            {
                dataReader.Read(ref count);

                for (int index = 0; index < count; index++)
                {
                    bool textureKey = default;
                    int length = 0;

                    dataReader.ReadWithMagicAndSize(ref textureKey, TexkMagic);
                    dataReader.Read(ref length);

                    specState._textureArrayFromPoolSpecialization[textureKey] = length;
                }
            }'''

SSS_READ_NEW = '''            ushort count = 0;
            dataReader.Read(ref count);

            if (count > 0)
            {
                Dictionary<TextureKey, Box<TextureSpecializationState>> textureSpec = new(count);
                specState._textureSpecialization = textureSpec;

                for (int index = 0; index < count; index++)
                {
                    TextureKey textureKey = default;
                    Box<TextureSpecializationState> textureState = new();

                    dataReader.ReadWithMagicAndSize(ref textureKey, TexkMagic);
                    dataReader.ReadWithMagicAndSize(ref textureState.Value, TexsMagic);

                    textureSpec[textureKey] = textureState;
                }
            }

            if ((specState._queriedState & QueriedStateFlags.TextureArrayFromBuffer) == QueriedStateFlags.TextureArrayFromBuffer)
            {
                dataReader.Read(ref count);

                if (count > 0)
                {
                    Dictionary<TextureKey, int> arrayFromBuffer = new(count);
                    specState._textureArrayFromBufferSpecialization = arrayFromBuffer;

                    for (int index = 0; index < count; index++)
                    {
                        TextureKey textureKey = default;
                        int length = 0;

                        dataReader.ReadWithMagicAndSize(ref textureKey, TexkMagic);
                        dataReader.Read(ref length);

                        arrayFromBuffer[textureKey] = length;
                    }
                }
            }

            if ((specState._queriedState & QueriedStateFlags.TextureArrayFromPool) == QueriedStateFlags.TextureArrayFromPool)
            {
                dataReader.Read(ref count);

                for (int index = 0; index < count; index++)
                {
                    bool textureKey = default;
                    int length = 0;

                    dataReader.ReadWithMagicAndSize(ref textureKey, TexkMagic);
                    dataReader.Read(ref length);

                    if (textureKey)
                    {
                        specState._samplerPoolArrayLength = length;
                    }
                    else
                    {
                        specState._texturePoolArrayLength = length;
                    }
                }
            }'''

SSS_WRITE_OLD = '''            ushort count = (ushort)_textureSpecialization.Count;
            dataWriter.Write(ref count);

            foreach (KeyValuePair<TextureKey, Box<TextureSpecializationState>> kv in _textureSpecialization)
            {
                TextureKey textureKey = kv.Key;
                Box<TextureSpecializationState> textureState = kv.Value;

                dataWriter.WriteWithMagicAndSize(ref textureKey, TexkMagic);
                dataWriter.WriteWithMagicAndSize(ref textureState.Value, TexsMagic);
            }

            if ((_queriedState & QueriedStateFlags.TextureArrayFromBuffer) == QueriedStateFlags.TextureArrayFromBuffer)
            {
                count = (ushort)_textureArrayFromBufferSpecialization.Count;
                dataWriter.Write(ref count);

                foreach (KeyValuePair<TextureKey, int> kv in _textureArrayFromBufferSpecialization)
                {
                    TextureKey textureKey = kv.Key;
                    int length = kv.Value;

                    dataWriter.WriteWithMagicAndSize(ref textureKey, TexkMagic);
                    dataWriter.Write(ref length);
                }
            }

            if ((_queriedState & QueriedStateFlags.TextureArrayFromPool) == QueriedStateFlags.TextureArrayFromPool)
            {
                count = (ushort)_textureArrayFromPoolSpecialization.Count;
                dataWriter.Write(ref count);

                foreach (KeyValuePair<bool, int> kv in _textureArrayFromPoolSpecialization)
                {
                    bool textureKey = kv.Key;
                    int length = kv.Value;

                    dataWriter.WriteWithMagicAndSize(ref textureKey, TexkMagic);
                    dataWriter.Write(ref length);
                }
            }'''

SSS_WRITE_NEW = '''            if (_textureSpecialization != null)
            {
                ushort count = (ushort)_textureSpecialization.Count;
                dataWriter.Write(ref count);

                foreach (KeyValuePair<TextureKey, Box<TextureSpecializationState>> kv in _textureSpecialization)
                {
                    TextureKey textureKey = kv.Key;
                    Box<TextureSpecializationState> textureState = kv.Value;

                    dataWriter.WriteWithMagicAndSize(ref textureKey, TexkMagic);
                    dataWriter.WriteWithMagicAndSize(ref textureState.Value, TexsMagic);
                }
            }
            else if (_allTextures != null)
            {
                ushort count = (ushort)_allTextures.Length;
                dataWriter.Write(ref count);

                for (int index = 0; index < _allTextures.Length; index++)
                {
                    TextureKey textureKey = _allTextures[index].Key;
                    Box<TextureSpecializationState> textureState = _allTextures[index].Value;

                    dataWriter.WriteWithMagicAndSize(ref textureKey, TexkMagic);
                    dataWriter.WriteWithMagicAndSize(ref textureState.Value, TexsMagic);
                }
            }
            else
            {
                ushort count = 0;
                dataWriter.Write(ref count);
            }

            if ((_queriedState & QueriedStateFlags.TextureArrayFromBuffer) == QueriedStateFlags.TextureArrayFromBuffer)
            {
                ushort count = (ushort)(_textureArrayFromBufferSpecialization?.Count ?? 0);
                dataWriter.Write(ref count);

                if (_textureArrayFromBufferSpecialization != null)
                {
                    foreach (KeyValuePair<TextureKey, int> kv in _textureArrayFromBufferSpecialization)
                    {
                        TextureKey textureKey = kv.Key;
                        int length = kv.Value;

                        dataWriter.WriteWithMagicAndSize(ref textureKey, TexkMagic);
                        dataWriter.Write(ref length);
                    }
                }
            }

            if ((_queriedState & QueriedStateFlags.TextureArrayFromPool) == QueriedStateFlags.TextureArrayFromPool)
            {
                ushort count = (ushort)((_texturePoolArrayLength >= 0 ? 1 : 0) + (_samplerPoolArrayLength >= 0 ? 1 : 0));
                dataWriter.Write(ref count);

                if (_texturePoolArrayLength >= 0)
                {
                    bool textureKey = false;
                    int length = _texturePoolArrayLength;
                    dataWriter.WriteWithMagicAndSize(ref textureKey, TexkMagic);
                    dataWriter.Write(ref length);
                }

                if (_samplerPoolArrayLength >= 0)
                {
                    bool textureKey = true;
                    int length = _samplerPoolArrayLength;
                    dataWriter.WriteWithMagicAndSize(ref textureKey, TexkMagic);
                    dataWriter.Write(ref length);
                }
            }'''

# 2. CachedShaderBindings.cs: replace LINQ .Select().ToArray() and .ToArray() with zero-closure indexed loops
CSB_LOOP_OLD = '''                TextureBindings[i] = stage.Info.Textures.Select(descriptor =>
                {
                    Target target = descriptor.Type != SamplerType.None ? ShaderTexture.GetTarget(descriptor.Type) : default;

                    TextureBindingInfo result = new(
                        target,
                        descriptor.Set,
                        descriptor.Binding,
                        descriptor.ArrayLength,
                        descriptor.CbufSlot,
                        descriptor.HandleIndex,
                        descriptor.Flags,
                        descriptor.Type == SamplerType.None);

                    if (descriptor.ArrayLength <= 1)
                    {
                        if (descriptor.Binding > maxTextureBinding)
                        {
                            maxTextureBinding = descriptor.Binding;
                        }

                        TextureCounts[i]++;
                    }

                    return result;
                }).ToArray();

                ImageBindings[i] = stage.Info.Images.Select(descriptor =>
                {
                    Target target = ShaderTexture.GetTarget(descriptor.Type);
                    FormatInfo formatInfo = ShaderTexture.GetFormatInfo(descriptor.Format);

                    TextureBindingInfo result = new(
                        target,
                        formatInfo,
                        descriptor.Set,
                        descriptor.Binding,
                        descriptor.ArrayLength,
                        descriptor.CbufSlot,
                        descriptor.HandleIndex,
                        descriptor.Flags);

                    if (descriptor.ArrayLength <= 1 && descriptor.Binding > maxImageBinding)
                    {
                        maxImageBinding = descriptor.Binding;
                    }

                    return result;
                }).ToArray();

                ConstantBufferBindings[i] = stage.Info.CBuffers.ToArray();
                StorageBufferBindings[i] = stage.Info.SBuffers.ToArray();'''

CSB_LOOP_NEW = '''                // RewindBox (adapt_shader_spec_lean_bindings_and_buffer_alloc_trims): direct indexed loops avoid
                // LINQ closure/iterator allocations and empty array allocations across ~12.6k cached shaders at launch.
                var textures = stage.Info.Textures;
                int texCount = textures.Count;
                if (texCount == 0)
                {
                    TextureBindings[i] = [];
                }
                else
                {
                    TextureBindingInfo[] texArray = new TextureBindingInfo[texCount];
                    int scalarTexCount = 0;

                    for (int j = 0; j < texCount; j++)
                    {
                        TextureDescriptor descriptor = textures[j];
                        Target target = descriptor.Type != SamplerType.None ? ShaderTexture.GetTarget(descriptor.Type) : default;

                        texArray[j] = new(
                            target,
                            descriptor.Set,
                            descriptor.Binding,
                            descriptor.ArrayLength,
                            descriptor.CbufSlot,
                            descriptor.HandleIndex,
                            descriptor.Flags,
                            descriptor.Type == SamplerType.None);

                        if (descriptor.ArrayLength <= 1)
                        {
                            if (descriptor.Binding > maxTextureBinding)
                            {
                                maxTextureBinding = descriptor.Binding;
                            }

                            scalarTexCount++;
                        }
                    }

                    TextureCounts[i] = scalarTexCount;
                    TextureBindings[i] = texArray;
                }

                var images = stage.Info.Images;
                int imgCount = images.Count;
                if (imgCount == 0)
                {
                    ImageBindings[i] = [];
                }
                else
                {
                    TextureBindingInfo[] imgArray = new TextureBindingInfo[imgCount];

                    for (int j = 0; j < imgCount; j++)
                    {
                        TextureDescriptor descriptor = images[j];
                        Target target = ShaderTexture.GetTarget(descriptor.Type);
                        FormatInfo formatInfo = ShaderTexture.GetFormatInfo(descriptor.Format);

                        imgArray[j] = new(
                            target,
                            formatInfo,
                            descriptor.Set,
                            descriptor.Binding,
                            descriptor.ArrayLength,
                            descriptor.CbufSlot,
                            descriptor.HandleIndex,
                            descriptor.Flags);

                        if (descriptor.ArrayLength <= 1 && descriptor.Binding > maxImageBinding)
                        {
                            maxImageBinding = descriptor.Binding;
                        }
                    }

                    ImageBindings[i] = imgArray;
                }

                var cbuffers = stage.Info.CBuffers;
                int cbCount = cbuffers.Count;
                if (cbCount == 0)
                {
                    ConstantBufferBindings[i] = [];
                }
                else
                {
                    BufferDescriptor[] cbArray = new BufferDescriptor[cbCount];
                    for (int j = 0; j < cbCount; j++)
                    {
                        cbArray[j] = cbuffers[j];
                    }

                    ConstantBufferBindings[i] = cbArray;
                }

                var sbuffers = stage.Info.SBuffers;
                int sbCount = sbuffers.Count;
                if (sbCount == 0)
                {
                    StorageBufferBindings[i] = [];
                }
                else
                {
                    BufferDescriptor[] sbArray = new BufferDescriptor[sbCount];
                    for (int j = 0; j < sbCount; j++)
                    {
                        sbArray[j] = sbuffers[j];
                    }

                    StorageBufferBindings[i] = sbArray;
                }'''

# 3. Buffer.cs: lazy System.Threading.Lock (replaces undisposed ReaderWriterLockSlim) + lazy delegates
BUF_FIELDS_OLD = '''        private readonly RegionSignal _unifiedWritePreAction;'''

BUF_FIELDS_NEW = '''        private RegionSignal _unifiedWritePreAction;'''

BUF_FIELDS2_OLD = '''        private readonly RegionSignal _externalFlushDelegate;
        private readonly Action<ulong, ulong> _loadDelegate;
        private readonly Action<ulong, ulong> _modifiedDelegate;

        private HashSet<MultiRangeBuffer> _virtualDependencies;
        private int _cacheDependencyCount;
        private readonly ReaderWriterLockSlim _virtualDependenciesLock;'''

BUF_FIELDS2_NEW = '''        private RegionSignal _externalFlushDelegate;
        private Action<ulong, ulong> _loadDelegate;
        private Action<ulong, ulong> _modifiedDelegate;

        private HashSet<MultiRangeBuffer> _virtualDependencies;
        private int _cacheDependencyCount;
        // RewindBox (adapt_shader_spec_lean_bindings_and_buffer_alloc_trims): lazy Lock replaces eager
        // ReaderWriterLockSlim (99.9% of buffers have no virtual MultiRangeBuffer dependencies).
        private Lock _virtualDependenciesLock;'''

BUF_FIELDS3_OLD = '''        private readonly Action<ulong, ulong> _syncPreRangeAction;
        private readonly Action<ulong, ulong> _syncRangeAction;'''

BUF_FIELDS3_NEW = '''        private Action<ulong, ulong> _syncPreRangeAction;
        private Action<ulong, ulong> _syncRangeAction;'''

BUF_CTOR_OLD = '''            _externalFlushDelegate = ExternalFlush;
            _loadDelegate = LoadRegion;
            _modifiedDelegate = RegionModified;
            _unifiedWritePreAction = OnUnifiedCpuWrite;

            // Always overwrite inherited tracking handles so a non-unified merged buffer never keeps a stale write pre-action.
            RegisterUnifiedWritePreAction(_isHostUnified ? _unifiedWritePreAction : null);

            _virtualDependenciesLock = new ReaderWriterLockSlim();

            _syncPreRangeAction = SyncPreRangeAction;
            _syncRangeAction = SyncRangeAction;'''

BUF_CTOR_NEW = '''            if (_isHostUnified)
            {
                _unifiedWritePreAction = OnUnifiedCpuWrite;
            }

            // Always overwrite inherited tracking handles so a non-unified merged buffer never keeps a stale write pre-action.
            RegisterUnifiedWritePreAction(_isHostUnified ? _unifiedWritePreAction : null);'''

BUF_MODIFIED_CALL_OLD = '''                _memoryTrackingGranular.QueryModified(address, size, _modifiedDelegate, _context.SequenceNumber);'''

BUF_MODIFIED_CALL_NEW = '''                _memoryTrackingGranular.QueryModified(address, size, _modifiedDelegate ??= RegionModified, _context.SequenceNumber);'''

BUF_LOAD1_OLD = '''                        _modifiedRanges.ExcludeModifiedRegions(Address, Size, _loadDelegate);'''

BUF_LOAD1_NEW = '''                        _modifiedRanges.ExcludeModifiedRegions(Address, Size, _loadDelegate ??= LoadRegion);'''

BUF_LOAD2_OLD = '''                        _modifiedRanges.ExcludeModifiedRegions(_dirtyStart, _dirtyEnd - _dirtyStart, _loadDelegate);'''

BUF_LOAD2_NEW = '''                        _modifiedRanges.ExcludeModifiedRegions(_dirtyStart, _dirtyEnd - _dirtyStart, _loadDelegate ??= LoadRegion);'''

BUF_LOAD3_OLD = '''                _modifiedRanges.ExcludeModifiedRegions(mAddress, mSize, _loadDelegate);'''

BUF_LOAD3_NEW = '''                _modifiedRanges.ExcludeModifiedRegions(mAddress, mSize, _loadDelegate ??= LoadRegion);'''

BUF_SYNC_OLD = '''                    _modifiedRanges?.GetRangesAtSync(Address, Size, _context.SyncNumber, _syncPreRangeAction);
                }
            }

            return false;
        }
        
        void SyncPreRangeAction(ulong address, ulong size)
        {
            _preFlush.CopyModified(address, size);
        }

        /// <summary>
        /// Action to be performed when a syncpoint is reached after modification.
        /// This will register read/write tracking to flush the buffer from GPU when its memory is used.
        /// </summary>
        /// <inheritdoc/>
        public bool SyncAction(bool syncpoint)
        {
            _syncActionRegistered = false;

            if (_bufferInherited)
            {
                return true;
            }

            if (_useGranular)
            {
                _modifiedRanges?.GetRanges(Address, Size, _syncRangeAction);
            }
            else
            {
                _memoryTracking.RegisterAction(_externalFlushDelegate);
                SynchronizeMemory(Address, Size);
            }

            return true;
        }
        
        void SyncRangeAction(ulong address, ulong size)
        {
            _memoryTrackingGranular.RegisterAction(address, size, _externalFlushDelegate);
            SynchronizeMemory(address, size);
        }'''

BUF_SYNC_NEW = '''                    _modifiedRanges?.GetRangesAtSync(Address, Size, _context.SyncNumber, _syncPreRangeAction ??= SyncPreRangeAction);
                }
            }

            return false;
        }
        
        void SyncPreRangeAction(ulong address, ulong size)
        {
            _preFlush.CopyModified(address, size);
        }

        /// <summary>
        /// Action to be performed when a syncpoint is reached after modification.
        /// This will register read/write tracking to flush the buffer from GPU when its memory is used.
        /// </summary>
        /// <inheritdoc/>
        public bool SyncAction(bool syncpoint)
        {
            _syncActionRegistered = false;

            if (_bufferInherited)
            {
                return true;
            }

            if (_useGranular)
            {
                _modifiedRanges?.GetRanges(Address, Size, _syncRangeAction ??= SyncRangeAction);
            }
            else
            {
                _memoryTracking.RegisterAction(_externalFlushDelegate ??= ExternalFlush);
                SynchronizeMemory(Address, Size);
            }

            return true;
        }
        
        void SyncRangeAction(ulong address, ulong size)
        {
            _memoryTrackingGranular.RegisterAction(address, size, _externalFlushDelegate ??= ExternalFlush);
            SynchronizeMemory(address, size);
        }'''

BUF_INHERIT_OLD = '''                void RegisterRangeAction(ulong address, ulong size)
                {
                    if (_useGranular)
                    {
                        _memoryTrackingGranular.RegisterAction(address, size, _externalFlushDelegate);
                    }
                    else
                    {
                        _memoryTracking.RegisterAction(_externalFlushDelegate);
                    }
                }'''

BUF_INHERIT_NEW = '''                RegionSignal flushDelegate = _externalFlushDelegate ??= ExternalFlush;

                void RegisterRangeAction(ulong address, ulong size)
                {
                    if (_useGranular)
                    {
                        _memoryTrackingGranular.RegisterAction(address, size, flushDelegate);
                    }
                    else
                    {
                        _memoryTracking.RegisterAction(flushDelegate);
                    }
                }'''

BUF_CAN_EVICT_OLD = '''            _virtualDependenciesLock.EnterReadLock();

            try
            {
                return _virtualDependencies == null || _virtualDependencies.Count == 0;
            }
            finally
            {
                _virtualDependenciesLock.ExitReadLock();
            }'''

BUF_CAN_EVICT_NEW = '''            Lock depLock = Volatile.Read(ref _virtualDependenciesLock);
            if (depLock == null)
            {
                return true;
            }

            lock (depLock)
            {
                return _virtualDependencies == null || _virtualDependencies.Count == 0;
            }'''

BUF_FLUSH_OLD = '''                _virtualDependenciesLock.EnterReadLock();
                bool hasVirtual = _virtualDependencies != null;
                _virtualDependenciesLock.ExitReadLock();'''

BUF_FLUSH_NEW = '''                Lock depLock = Volatile.Read(ref _virtualDependenciesLock);
                bool hasVirtual = false;
                if (depLock != null)
                {
                    lock (depLock)
                    {
                        hasVirtual = _virtualDependencies != null;
                    }
                }'''

BUF_ADD_REM_OLD = '''        public void AddVirtualDependency(MultiRangeBuffer virtualBuffer)
        {
            _virtualDependenciesLock.EnterWriteLock();

            try
            {
                (_virtualDependencies ??= []).Add(virtualBuffer);
            }
            finally
            {
                _virtualDependenciesLock.ExitWriteLock();
            }
        }

        /// <summary>
        /// Removes a virtual buffer dependency, indicating that a virtual buffer no longer depends on data from this buffer.
        /// </summary>
        /// <param name="virtualBuffer">Dependant virtual buffer</param>
        public void RemoveVirtualDependency(MultiRangeBuffer virtualBuffer)
        {
            _virtualDependenciesLock.EnterWriteLock();

            try
            {
                if (_virtualDependencies != null)
                {
                    _virtualDependencies.Remove(virtualBuffer);

                    if (_virtualDependencies.Count == 0)
                    {
                        _virtualDependencies = null;
                    }
                }
            }
            finally
            {
                _virtualDependenciesLock.ExitWriteLock();
            }
        }'''

BUF_ADD_REM_NEW = '''        public void AddVirtualDependency(MultiRangeBuffer virtualBuffer)
        {
            Lock depLock = Volatile.Read(ref _virtualDependenciesLock);
            if (depLock == null)
            {
                Lock created = new();
                depLock = Interlocked.CompareExchange(ref _virtualDependenciesLock, created, null) ?? created;
            }

            lock (depLock)
            {
                (_virtualDependencies ??= []).Add(virtualBuffer);
            }
        }

        /// <summary>
        /// Removes a virtual buffer dependency, indicating that a virtual buffer no longer depends on data from this buffer.
        /// </summary>
        /// <param name="virtualBuffer">Dependant virtual buffer</param>
        public void RemoveVirtualDependency(MultiRangeBuffer virtualBuffer)
        {
            Lock depLock = Volatile.Read(ref _virtualDependenciesLock);
            if (depLock == null)
            {
                return;
            }

            lock (depLock)
            {
                if (_virtualDependencies != null)
                {
                    _virtualDependencies.Remove(virtualBuffer);

                    if (_virtualDependencies.Count == 0)
                    {
                        _virtualDependencies = null;
                    }
                }
            }
        }'''

BUF_COPY_DEP_OLD = '''        private ReadOnlySpan<byte> CopyFromDependantVirtualBuffers(PinnedSpan<byte> data, ulong address, ulong size)
        {
            _virtualDependenciesLock.EnterReadLock();

            try
            {
                if (_virtualDependencies != null)
                {
                    return CopyFromDependantVirtualBuffersImpl(data, address, size);
                }

                return data.Get();
            }
            finally
            {
                _virtualDependenciesLock.ExitReadLock();
            }
        }'''

BUF_COPY_DEP_NEW = '''        private ReadOnlySpan<byte> CopyFromDependantVirtualBuffers(PinnedSpan<byte> data, ulong address, ulong size)
        {
            Lock depLock = Volatile.Read(ref _virtualDependenciesLock);
            if (depLock == null)
            {
                return data.Get();
            }

            lock (depLock)
            {
                if (_virtualDependencies != null)
                {
                    return CopyFromDependantVirtualBuffersImpl(data, address, size);
                }

                return data.Get();
            }
        }'''


# 4. ShaderProgramInfo.cs: singleton ReadOnlyCollection<T>.Empty for empty arrays (~70k fewer permanent Gen2 objects on SSBU)
SPI_CTOR_OLD = '''            CBuffers = Array.AsReadOnly(cBuffers);
            SBuffers = Array.AsReadOnly(sBuffers);
            Textures = Array.AsReadOnly(textures);
            Images = Array.AsReadOnly(images);'''

SPI_CTOR_NEW = '''            // RewindBox (adapt_shader_spec_lean_bindings_and_buffer_alloc_trims): reuse ReadOnlyCollection<T>.Empty
            // singleton instead of allocating new empty wrapper objects for every stage of every cached shader.
            CBuffers = cBuffers.Length == 0 ? ReadOnlyCollection<BufferDescriptor>.Empty : Array.AsReadOnly(cBuffers);
            SBuffers = sBuffers.Length == 0 ? ReadOnlyCollection<BufferDescriptor>.Empty : Array.AsReadOnly(sBuffers);
            Textures = textures.Length == 0 ? ReadOnlyCollection<TextureDescriptor>.Empty : Array.AsReadOnly(textures);
            Images = images.Length == 0 ? ReadOnlyCollection<TextureDescriptor>.Empty : Array.AsReadOnly(images);'''

# 5. Texture.cs: lazy _views list (eliminates List<Texture> allocation on ~98% of textures without child views)
TEX_HAS_VIEWS_OLD = '''        public bool HasViews => _views.Count > 0;'''

TEX_HAS_VIEWS_NEW = '''        public bool HasViews => _views != null && _views.Count > 0;'''

TEX_INIT_OLD = '''            _views = [];
            _poolOwners = [];'''

TEX_INIT_NEW = '''            _poolOwners = [];'''

TEX_ADD_VIEW_OLD = '''            _views.Add(texture);

            texture._viewStorage = this;

            Group.UpdateViews(_views, texture);'''

TEX_ADD_VIEW_NEW = '''            (_views ??= new List<Texture>(2)).Add(texture);

            texture._viewStorage = this;

            Group.UpdateViews(_views, texture);'''

TEX_REM_VIEW_OLD = '''            _views.Remove(texture);

            Group.RemoveView(_views, texture);'''

TEX_REM_VIEW_NEW = '''            if (_views != null)
            {
                _views.Remove(texture);

                Group.RemoveView(_views, texture);
            }'''

TEX_SCALE_OLD = '''                // All views must be recreated against the new storage.

                foreach (Texture view in _views)
                {
                    Logger.Debug?.Print(LogClass.Gpu, $"  Recreating view {Info.Width}x{Info.Height} {Info.FormatInfo.Format}.");
                    view.ScaleFactor = scale;

                    TextureCreateInfo viewCreateInfo = TextureCache.GetCreateInfo(view.Info, _context.Capabilities, scale);
                    ITexture newView = HostTexture.CreateView(viewCreateInfo, view.FirstLayer - FirstLayer, view.FirstLevel - FirstLevel);

                    view.ReplaceStorage(newView);
                    AssignScaleMode(view, newScaleMode); // RewindBox (adapt_array_sync_epochs)
                }
            }

            if (ScaleMode != newScaleMode)
            {
                AssignScaleMode(this, newScaleMode); // RewindBox (adapt_array_sync_epochs)

                foreach (Texture view in _views)
                {
                    AssignScaleMode(view, newScaleMode); // RewindBox (adapt_array_sync_epochs): same statement as above
                }
            }'''

TEX_SCALE_NEW = '''                // All views must be recreated against the new storage.

                if (_views != null)
                {
                    foreach (Texture view in _views)
                    {
                        Logger.Debug?.Print(LogClass.Gpu, $"  Recreating view {Info.Width}x{Info.Height} {Info.FormatInfo.Format}.");
                        view.ScaleFactor = scale;

                        TextureCreateInfo viewCreateInfo = TextureCache.GetCreateInfo(view.Info, _context.Capabilities, scale);
                        ITexture newView = HostTexture.CreateView(viewCreateInfo, view.FirstLayer - FirstLayer, view.FirstLevel - FirstLevel);

                        view.ReplaceStorage(newView);
                        AssignScaleMode(view, newScaleMode); // RewindBox (adapt_array_sync_epochs)
                    }
                }
            }

            if (ScaleMode != newScaleMode)
            {
                AssignScaleMode(this, newScaleMode); // RewindBox (adapt_array_sync_epochs)

                if (_views != null)
                {
                    foreach (Texture view in _views)
                    {
                        AssignScaleMode(view, newScaleMode); // RewindBox (adapt_array_sync_epochs): same statement as above
                    }
                }
            }'''

TEX_REPLACE_OLD = '''            // If this texture has views, they must be given to the new parent.
            if (_views.Count > 0)'''

TEX_REPLACE_NEW = '''            // If this texture has views, they must be given to the new parent.
            if (_views != null && _views.Count > 0)'''

TEX_DISPOSE_OLD = '''            if (_referenceCount == 0 && _views.Count == 0)'''

TEX_DISPOSE_NEW = '''            if (_referenceCount == 0 && (_views == null || _views.Count == 0))'''


def apply(source: Path) -> list[Path]:
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        assert actual == expected, f'{rel} digest drift: {actual} != {expected}'

    sss = source / SHADER_SPEC_STATE
    once(sss, SSS_FIELDS_OLD, SSS_FIELDS_NEW)
    once(sss, SSS_PREPARE_OLD, SSS_PREPARE_NEW)
    once(sss, SSS_ARRAY_REG_OLD, SSS_ARRAY_REG_NEW)
    once(sss, SSS_ARRAY_QUERY_OLD, SSS_ARRAY_QUERY_NEW)
    once(sss, SSS_ARRAY_GET_OLD, SSS_ARRAY_GET_NEW)
    once(sss, SSS_MATCHES_TEX_OLD, SSS_MATCHES_TEX_NEW)
    once(sss, SSS_READ_OLD, SSS_READ_NEW)
    once(sss, SSS_WRITE_OLD, SSS_WRITE_NEW)

    csb = source / CACHED_SHADER_BINDINGS
    once(csb, CSB_LOOP_OLD, CSB_LOOP_NEW)

    spi = source / SHADER_PROGRAM_INFO
    once(spi, SPI_CTOR_OLD, SPI_CTOR_NEW)

    buf = source / GPU_BUFFER
    once(buf, BUF_FIELDS_OLD, BUF_FIELDS_NEW)
    once(buf, BUF_FIELDS2_OLD, BUF_FIELDS2_NEW)
    once(buf, BUF_FIELDS3_OLD, BUF_FIELDS3_NEW)
    once(buf, BUF_CTOR_OLD, BUF_CTOR_NEW)
    once(buf, BUF_MODIFIED_CALL_OLD, BUF_MODIFIED_CALL_NEW)
    once(buf, BUF_LOAD1_OLD, BUF_LOAD1_NEW)
    once(buf, BUF_LOAD2_OLD, BUF_LOAD2_NEW)
    once(buf, BUF_LOAD3_OLD, BUF_LOAD3_NEW)
    once(buf, BUF_SYNC_OLD, BUF_SYNC_NEW)
    once(buf, BUF_INHERIT_OLD, BUF_INHERIT_NEW)
    once(buf, BUF_CAN_EVICT_OLD, BUF_CAN_EVICT_NEW)
    once(buf, BUF_FLUSH_OLD, BUF_FLUSH_NEW)
    once(buf, BUF_ADD_REM_OLD, BUF_ADD_REM_NEW)
    once(buf, BUF_COPY_DEP_OLD, BUF_COPY_DEP_NEW)

    tex = source / GPU_TEXTURE
    once(tex, TEX_HAS_VIEWS_OLD, TEX_HAS_VIEWS_NEW)
    once(tex, TEX_INIT_OLD, TEX_INIT_NEW)
    once(tex, TEX_ADD_VIEW_OLD, TEX_ADD_VIEW_NEW)
    once(tex, TEX_REM_VIEW_OLD, TEX_REM_VIEW_NEW)
    once(tex, TEX_SCALE_OLD, TEX_SCALE_NEW)
    once(tex, TEX_REPLACE_OLD, TEX_REPLACE_NEW)
    once(tex, TEX_DISPOSE_OLD, TEX_DISPOSE_NEW)

    return [source / rel for rel in BASELINE]
