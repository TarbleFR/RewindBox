"""MeloNX Lot 47 (IPA 913 / Lot 46 Segment 20 physical Deep Optimization, Hogwarts Legacy 0100F7E00C70E000):

- Axis V1 / P0 Visual Defect (SpirvGenerator.cs, Instructions.cs, InstEmitAluHelper.cs, InstEmitFloatComparison.cs,
  DiskCacheHostStorage.cs — strictly gated by SpirvNanScrub.Enabled = Hogwarts Legacy only, 0% impact on SSBU):
  * Fix SpirvNanScrub.Scrub: previously clamped +/-Inf to HalfMaxBits = 65504.0f (0x477FE000u) and left finite
    FP32 values > 64512 untouched. UE4.27 Switch SceneColor, LightShaftBloom, Bloom, SkyAtmosphere and
    VolumetricFog render to R11G11B10F (MTLPixelFormatRG11B10Float), whose max finite channel values are 65024 (R/G)
    and 64512 (B); writing 65504.0f rounded all three channels straight back to (+Inf, +Inf, +Inf), and finite
    1/denormal or rsqrt(denormal) values (> 65504) overflowed both R11G11B10F and RGBA16F to +Inf.
  * Replace Scrub with a 9-op integer-bit clamp (2 fewer SPIR-V ops than before): NaN -> 0.0f; for half/R11G11B10F
    targets (FragmentOutputColor, non-FP32 ImageStore, PackHalf2x16), clamp all |x| > 16384.0f (0x46800000u, exact
    in FP32/FP16/R11G11B10F with 3x additive-blend headroom < 64512) to +/-16384.0f; for explicit 32-bit float
    ImageStore (R32Float/R32G32Float/R32G32B32A32Float), preserve finite FP32 values and clamp +/-Inf -> +/-64512.0f.
  * Add SpirvNanScrub.EmitIsNanFP32 (3-op integer-bit test: (bitcast<u32>(v) & 0x7FFFFFFFu) > 0x7F800000u) in
    Instructions.GenerateIsNan (!FP64) so UE4 isnan()/isfinite() guards cannot be constant-folded to false by Metal
    MTLMathModeFast (-ffinite-math-only).
  * Scrub FP32 inputs in Instructions.GeneratePackHalf2x16 when SpirvNanScrub.Enabled so packed f16 storage never
    receives NaN/Inf.
  * Re-enable targeted .FTZ denormal flush in InstEmitFloatComparison ONLY when SpirvNanScrub.Enabled && op.Ftz &&
    comparing an FP32 value against constant 0.0f (Fcmp srcC, Fset/Fsetp against RZ/0.0f), preventing denormals from
    slipping past `denom != 0.0` guards into 1/denom -> Inf without Lot 25's universal IR/GC bloat.
  * Bump DiskCacheHostStorage.NanScrubCodeGenVersionStep (0x0001_0000 -> 0x0002_0000) while keeping
    UnscrubbedCodeGenVersion unchanged so ONLY Hogwarts Legacy retranslates once from its guest shader cache.
- Axis D32 (DescriptorSetUpdater.cs, ShaderCollection.cs):
  * Correctness fix: DescriptorSetUpdater.SetImage(int, Auto<DisposableImageView>) now calls MarkImageDirty(binding)
    and clears _bufferImageRefs[binding] / _bufferImageVersions[binding] so O(1) UsedImage mask elision never skips
    an updated binding on the same synced program.
  * Remove the overly strict `ta.Length != count` rejection in TryUpdateAndBindSet2ArrayCompact (WriteCompactSet2Data
    already uses TextureArray.CopyImageInfosTo which clamps to count and dummy-fills any tail).
  * Fix double decrement of BypassRemaining and enable the Set 0 zero-copy/stackalloc streaming fast path for
    mirrored UBO shaders that have already entered WrittenSetCache bypass with zero persistent Uniform entries
    (ShaderCollection.HasPersistentUniformEntries).
- Axis D33 (PipelineBase.cs, BufferHolder.cs, MultiFenceHolder.cs, BufferUsageBitmap.cs):
  * Convert remaining graphics-only SignalStateChange() calls in PipelineBase (SetBlendState(AdvancedBlendDescriptor),
    SetDepthMode, SetDepthTest, SetFaceCulling, SetFrontFace, SetRenderTargetsInternal, SetStencilTest, SetProgram)
    to graphics-only / compute-only dirtying with field-change guards on non-dynamic fallbacks.
  * Track per-binding max vertex attribute end and used-binding mask in PipelineBase.SetVertexAttribs so
    SetVertexBuffers elides SignalGraphicsStateChange() / CreatePipeline() (~2.5 KiB struct copy +
    CanonicalizeVertexInput + hash lookup) when only a dynamic non-zero, non-truncated stride changes on MoltenVK
    with VK_EXT_extended_dynamic_state and all referenced bindings are bound.
  * Eliminate redundant WaitForFences(offset, dataSize) in BufferHolder.SetData when isRented && !needsFlush (line 975
    already proved zero overlap across all 16 CBs via IsBufferRangeInUse), and filter MultiFenceHolder.WaitForFencesImpl
    by BufferUsageBitmap.ReadCbMask before zero-initializing stack fence buffers when size > 0.

No physical iPhone visual, FPS, or RAM gain claimed until measured on device. Fail closed on drift.
"""
from __future__ import annotations

import hashlib
from pathlib import Path


def _replace_once(text: str, old: str, new: str, label: str) -> str:
    count = text.count(old)
    if count != 1:
        raise RuntimeError(
            f'adapt_nan_scrub_r11g11b10_isnan_ftz_set2_compact_and_hotpaths: {label}: expected 1 match, found {count}'
        )
    return text.replace(old, new, 1)


SPIRV_GEN = 'src/Ryujinx.Graphics.Shader/CodeGen/Spirv/SpirvGenerator.cs'
SPIRV_INST = 'src/Ryujinx.Graphics.Shader/CodeGen/Spirv/Instructions.cs'
ALU_HELPER = 'src/Ryujinx.Graphics.Shader/Instructions/InstEmitAluHelper.cs'
FLOAT_CMP = 'src/Ryujinx.Graphics.Shader/Instructions/InstEmitFloatComparison.cs'
DISK_CACHE = 'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/DiskCacheHostStorage.cs'
DSU = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs'
SHADER_COLL = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
PB = 'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs'
BH = 'src/Ryujinx.Graphics.Vulkan/BufferHolder.cs'
MFH = 'src/Ryujinx.Graphics.Vulkan/MultiFenceHolder.cs'
BUB = 'src/Ryujinx.Graphics.Vulkan/BufferUsageBitmap.cs'

BASELINE = {
    SPIRV_GEN: '79316fa23a2afdb3e6d25941967ed026ce4d70d77de8a2268ba31dc4ef8246ec',
    SPIRV_INST: '73112a5d2e38dcb65795ce6d3d2cd543cd3e0f80e1b7e9bfae3bf949a649f0fa',
    ALU_HELPER: '9081e3e621cad3ccffca5610c4c3df6a90b3992bd18d92def8a63e42417b78f7',
    FLOAT_CMP: 'b99a8b0b539944c6b2e9735b4f0218c1b3ba8bbbaeee042cb390220a8796adc9',
    DISK_CACHE: '6e99f0f35af9b0514aaa7927da332724f3b9d885a5fced92b6e2e170a371c1bb',
    DSU: 'ec60ace49be1d5ea522c54c49d967a7e0a2f44673bb8d56ba2ecb7b9937cb578',
    SHADER_COLL: 'e96d4f2292e48f3945ea0fa4f8c40a4835bee74888157e90c83fe3fd98c54ef8',
    PB: '12f6387492d63dd8d5893022a9fbd6ae6326e7cf78a1523e647861127820a9d1',
    BH: '9ee5c141292d9f7f5ab8fbe1acb8e8ad3a30275f40a702528d008b5c688f431f',
    MFH: '3e012553d33a687ad78d2087a3241bf63abd9e44672c2c89f31d5073cffb0d64',
    BUB: 'd6c0c44f10bb9c7f3f4de3dd2cea17b60e292df6de8a6cb3374e6dc41b308308',
}

# 1. SpirvGenerator.cs: R11G11B10F/FP16-safe finite HDR scrub + fast-math-immune integer-bit IsNan
SPIRV_GEN_OLD = """        public const uint ExponentMask = 0x7F800000u;
        public const uint MantissaMask = 0x007FFFFFu;
        public const uint SignMask = 0x80000000u;
        public const uint HalfMaxBits = 0x477FE000u; // 65504, the largest finite half

        // NaN -> 0, +/-Inf -> +/-65504, finite values unchanged. Integer bit tests, so fast math cannot fold them away.
        public static SpvInstruction Scrub(Spv.Generator.Module module, SpvInstruction value)
        {
            SpvInstruction u32 = module.TypeInt(32, 0);
            SpvInstruction f32 = module.TypeFloat(32);
            SpvInstruction boolType = module.TypeBool();

            SpvInstruction bits = module.Bitcast(u32, value);
            SpvInstruction exponentMask = module.Constant(u32, ExponentMask);
            SpvInstruction nonFinite = module.IEqual(boolType, module.BitwiseAnd(u32, bits, exponentMask), exponentMask);
            SpvInstruction mantissa = module.BitwiseAnd(u32, bits, module.Constant(u32, MantissaMask));
            SpvInstruction isNan = module.LogicalAnd(boolType, nonFinite, module.INotEqual(boolType, mantissa, module.Constant(u32, 0u)));
            SpvInstruction signedHalfMax = module.Bitcast(f32, module.BitwiseOr(u32,
                module.BitwiseAnd(u32, bits, module.Constant(u32, SignMask)), module.Constant(u32, HalfMaxBits)));
            SpvInstruction replacement = module.Select(f32, isNan, module.Constant(f32, 0f), signedHalfMax);

            return module.Select(f32, nonFinite, replacement, value);
        }"""

SPIRV_GEN_NEW = """        public const uint ExponentMask = 0x7F800000u;
        public const uint MantissaMask = 0x007FFFFFu;
        public const uint SignMask = 0x80000000u;
        public const uint AbsMask = 0x7FFFFFFFu;
        public const uint HalfMaxBits = 0x477FE000u; // 65504, the largest finite half (overflows R11G11B10F B max 64512)
        public const uint R11G11B10MaxBits = 0x477C0000u; // 64512, largest value finite in both R11G11B10F and FP16
        public const uint HalfFloatSafeMaxBits = 0x46800000u; // 16384, exact in FP32/FP16/R11G11B10F with 3x additive headroom

        // RewindBox (adapt_nan_scrub_r11g11b10_isnan_ftz_set2_compact_and_hotpaths): integer bit tests immune to Metal
        // MTLMathModeFast (-ffinite-math-only). NaN -> 0; clampHalfFloat=true clamps |x| > 16384 (including +/-Inf and
        // finite 1/denormal spikes that overflow R11G11B10F/FP16) to +/-16384; clampHalfFloat=false preserves finite
        // FP32 values and clamps +/-Inf -> +/-64512.
        public static SpvInstruction Scrub(Spv.Generator.Module module, SpvInstruction value)
        {
            return Scrub(module, value, clampHalfFloat: true);
        }

        public static SpvInstruction Scrub(Spv.Generator.Module module, SpvInstruction value, bool clampHalfFloat)
        {
            SpvInstruction u32 = module.TypeInt(32, 0);
            SpvInstruction f32 = module.TypeFloat(32);
            SpvInstruction boolType = module.TypeBool();

            SpvInstruction bits = module.Bitcast(u32, value);
            SpvInstruction absBits = module.BitwiseAnd(u32, bits, module.Constant(u32, AbsMask));
            SpvInstruction isNan = module.UGreaterThan(boolType, absBits, module.Constant(u32, ExponentMask));
            uint triggerBits = clampHalfFloat ? HalfFloatSafeMaxBits : (ExponentMask - 1u);
            uint clampBits = clampHalfFloat ? HalfFloatSafeMaxBits : R11G11B10MaxBits;
            SpvInstruction needsScrub = module.UGreaterThan(boolType, absBits, module.Constant(u32, triggerBits));
            SpvInstruction signedLimit = module.Bitcast(f32, module.BitwiseOr(u32,
                module.BitwiseAnd(u32, bits, module.Constant(u32, SignMask)), module.Constant(u32, clampBits)));
            SpvInstruction replacement = module.Select(f32, isNan, module.Constant(f32, 0f), signedLimit);

            return module.Select(f32, needsScrub, replacement, value);
        }

        // Exact IEEE 754 FP32 NaN check via integer bits so Metal MTLMathModeFast cannot constant-fold OpIsNan to false.
        public static SpvInstruction EmitIsNanFP32(Spv.Generator.Module module, SpvInstruction value)
        {
            SpvInstruction u32 = module.TypeInt(32, 0);
            SpvInstruction boolType = module.TypeBool();
            SpvInstruction absBits = module.BitwiseAnd(u32, module.Bitcast(u32, value), module.Constant(u32, AbsMask));
            return module.UGreaterThan(boolType, absBits, module.Constant(u32, ExponentMask));
        }"""

# 2. Instructions.cs: format-aware ImageStore scrub, fast-math-immune GenerateIsNan, scrubbed GeneratePackHalf2x16
INST_IMAGE_OLD = """            // RewindBox (adapt_nan_scrub): an FP32 image store never writes NaN or Inf for the scrubbed title.
            if (SpirvNanScrub.Enabled && componentType == AggregateType.FP32)
            {
                for (int i = 0; i < ComponentsCount; i++)
                {
                    cElems[i] = SpirvNanScrub.Scrub(context, cElems[i]);
                }
            }"""

INST_IMAGE_NEW = """            // RewindBox (adapt_nan_scrub, adapt_nan_scrub_r11g11b10_isnan_ftz_set2_compact_and_hotpaths): an FP32 image
            // store never writes NaN/Inf, and non-FP32 float targets (R11G11B10F/FP16/Unknown) clamp to safe finite HDR range.
            if (SpirvNanScrub.Enabled && componentType == AggregateType.FP32)
            {
                bool clampHalfFloat = texOp.Format is not (
                    TextureFormat.R32Float or
                    TextureFormat.R32G32Float or
                    TextureFormat.R32G32B32A32Float);
                for (int i = 0; i < ComponentsCount; i++)
                {
                    cElems[i] = SpirvNanScrub.Scrub(context, cElems[i], clampHalfFloat);
                }
            }"""

INST_ISNAN_OLD = """            if (operation.Inst.HasFlag(Instruction.FP64))
            {
                result = context.IsNan(context.TypeBool(), context.GetFP64(source));
            }
            else
            {
                result = context.IsNan(context.TypeBool(), context.GetFP32(source));
            }"""

INST_ISNAN_NEW = """            if (operation.Inst.HasFlag(Instruction.FP64))
            {
                result = context.IsNan(context.TypeBool(), context.GetFP64(source));
            }
            else if (SpirvNanScrub.Enabled)
            {
                // RewindBox (adapt_nan_scrub_r11g11b10_isnan_ftz_set2_compact_and_hotpaths): integer-bit NaN test
                // prevents Metal MTLMathModeFast from constant-folding UE4 isnan()/isfinite() guards to false.
                result = SpirvNanScrub.EmitIsNanFP32(context, context.GetFP32(source));
            }
            else
            {
                result = context.IsNan(context.TypeBool(), context.GetFP32(source));
            }"""

INST_PACK_HALF_OLD = """        private static OperationResult GeneratePackHalf2x16(CodeGenContext context, AstOperation operation)
        {
            SpvInstruction value0 = context.GetFP32(operation.GetSource(0));
            SpvInstruction value1 = context.GetFP32(operation.GetSource(1));
            SpvInstruction vector = context.CompositeConstruct(context.TypeVector(context.TypeFP32(), 2), value0, value1);
            SpvInstruction result = context.GlslPackHalf2x16(context.TypeU32(), vector);

            return new OperationResult(AggregateType.U32, result);
        }"""

INST_PACK_HALF_NEW = """        private static OperationResult GeneratePackHalf2x16(CodeGenContext context, AstOperation operation)
        {
            SpvInstruction value0 = context.GetFP32(operation.GetSource(0));
            SpvInstruction value1 = context.GetFP32(operation.GetSource(1));
            if (SpirvNanScrub.Enabled)
            {
                value0 = SpirvNanScrub.Scrub(context, value0, clampHalfFloat: true);
                value1 = SpirvNanScrub.Scrub(context, value1, clampHalfFloat: true);
            }
            SpvInstruction vector = context.CompositeConstruct(context.TypeVector(context.TypeFP32(), 2), value0, value1);
            SpvInstruction result = context.GlslPackHalf2x16(context.TypeU32(), vector);

            return new OperationResult(AggregateType.U32, result);
        }"""

# 3. InstEmitAluHelper.cs: zero-constant helper for targeted Hogwarts-only .FTZ
ALU_HELPER_OLD = """        // Normal non-zero float (|c| >= FLT_MIN) or +/-Inf: every denormal compares identically to 0.0 against c.
        public static bool IsNormalNonZeroConstF32(Operand v) =>
            TryGetConstF32Bits(v, out int bits) && (bits & 0x7f800000) != 0 && (bits & 0x7fffffff) <= 0x7f800000;"""

ALU_HELPER_NEW = """        // Normal non-zero float (|c| >= FLT_MIN) or +/-Inf: every denormal compares identically to 0.0 against c.
        public static bool IsNormalNonZeroConstF32(Operand v) =>
            TryGetConstF32Bits(v, out int bits) && (bits & 0x7f800000) != 0 && (bits & 0x7fffffff) <= 0x7f800000;

        // RewindBox (adapt_nan_scrub_r11g11b10_isnan_ftz_set2_compact_and_hotpaths): exact +/-0.0f constant/RZ check
        // for targeted Hogwarts-only .FTZ denormal flush on zero-denominator guards (no universal IR bloat).
        public static bool IsZeroConstF32(Operand v) =>
            TryGetConstF32Bits(v, out int bits) && (bits & 0x7fffffff) == 0;"""

# 4. InstEmitFloatComparison.cs: targeted .FTZ flush ONLY on zero-comparisons when SpirvNanScrub.Enabled
FLOAT_CMP_CALLS_OLD = """        public static void FcmpR(EmitterContext context)
        {
            InstFcmpR op = context.GetOp<InstFcmpR>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcReg(context, op.SrcB);
            Operand srcC = GetSrcReg(context, op.SrcC);

            EmitFcmp(context, op.FComp, srcA, srcB, srcC, op.Dest);
        }

        public static void FcmpI(EmitterContext context)
        {
            InstFcmpI op = context.GetOp<InstFcmpI>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, Imm20ToFloat(op.Imm20));
            Operand srcC = GetSrcReg(context, op.SrcC);

            EmitFcmp(context, op.FComp, srcA, srcB, srcC, op.Dest);
        }

        public static void FcmpC(EmitterContext context)
        {
            InstFcmpC op = context.GetOp<InstFcmpC>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);
            Operand srcC = GetSrcReg(context, op.SrcC);

            EmitFcmp(context, op.FComp, srcA, srcB, srcC, op.Dest);
        }

        public static void FcmpRc(EmitterContext context)
        {
            InstFcmpRc op = context.GetOp<InstFcmpRc>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcReg(context, op.SrcC);
            Operand srcC = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);

            EmitFcmp(context, op.FComp, srcA, srcB, srcC, op.Dest);
        }

        public static void FsetR(EmitterContext context)
        {
            InstFsetR op = context.GetOp<InstFsetR>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcReg(context, op.SrcB);

            EmitFset(context, op.FComp, op.Bop, srcA, srcB, op.SrcPred, op.SrcPredInv, op.Dest, op.AbsA, op.AbsB, op.NegA, op.NegB, op.BVal, op.WriteCC);
        }

        public static void FsetC(EmitterContext context)
        {
            InstFsetC op = context.GetOp<InstFsetC>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);

            EmitFset(context, op.FComp, op.Bop, srcA, srcB, op.SrcPred, op.SrcPredInv, op.Dest, op.AbsA, op.AbsB, op.NegA, op.NegB, op.BVal, op.WriteCC);
        }

        public static void FsetI(EmitterContext context)
        {
            InstFsetI op = context.GetOp<InstFsetI>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, Imm20ToFloat(op.Imm20));

            EmitFset(context, op.FComp, op.Bop, srcA, srcB, op.SrcPred, op.SrcPredInv, op.Dest, op.AbsA, op.AbsB, op.NegA, op.NegB, op.BVal, op.WriteCC);
        }

        public static void FsetpR(EmitterContext context)
        {
            InstFsetpR op = context.GetOp<InstFsetpR>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcReg(context, op.SrcB);

            EmitFsetp(
                context,
                op.FComp,
                op.Bop,
                srcA,
                srcB,
                op.SrcPred,
                op.SrcPredInv,
                op.DestPred,
                op.DestPredInv,
                op.AbsA,
                op.AbsB,
                op.NegA,
                op.NegB,
                op.WriteCC);
        }

        public static void FsetpI(EmitterContext context)
        {
            InstFsetpI op = context.GetOp<InstFsetpI>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, Imm20ToFloat(op.Imm20));

            EmitFsetp(
                context,
                op.FComp,
                op.Bop,
                srcA,
                srcB,
                op.SrcPred,
                op.SrcPredInv,
                op.DestPred,
                op.DestPredInv,
                op.AbsA,
                op.AbsB,
                op.NegA,
                op.NegB,
                op.WriteCC);
        }

        public static void FsetpC(EmitterContext context)
        {
            InstFsetpC op = context.GetOp<InstFsetpC>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);

            EmitFsetp(
                context,
                op.FComp,
                op.Bop,
                srcA,
                srcB,
                op.SrcPred,
                op.SrcPredInv,
                op.DestPred,
                op.DestPredInv,
                op.AbsA,
                op.AbsB,
                op.NegA,
                op.NegB,
                op.WriteCC);
        }"""

FLOAT_CMP_CALLS_NEW = """        public static void FcmpR(EmitterContext context)
        {
            InstFcmpR op = context.GetOp<InstFcmpR>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcReg(context, op.SrcB);
            Operand srcC = GetSrcReg(context, op.SrcC);

            EmitFcmp(context, op.FComp, srcA, srcB, srcC, op.Dest, op.Ftz);
        }

        public static void FcmpI(EmitterContext context)
        {
            InstFcmpI op = context.GetOp<InstFcmpI>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, Imm20ToFloat(op.Imm20));
            Operand srcC = GetSrcReg(context, op.SrcC);

            EmitFcmp(context, op.FComp, srcA, srcB, srcC, op.Dest, op.Ftz);
        }

        public static void FcmpC(EmitterContext context)
        {
            InstFcmpC op = context.GetOp<InstFcmpC>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);
            Operand srcC = GetSrcReg(context, op.SrcC);

            EmitFcmp(context, op.FComp, srcA, srcB, srcC, op.Dest, op.Ftz);
        }

        public static void FcmpRc(EmitterContext context)
        {
            InstFcmpRc op = context.GetOp<InstFcmpRc>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcReg(context, op.SrcC);
            Operand srcC = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);

            EmitFcmp(context, op.FComp, srcA, srcB, srcC, op.Dest, op.Ftz);
        }

        public static void FsetR(EmitterContext context)
        {
            InstFsetR op = context.GetOp<InstFsetR>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcReg(context, op.SrcB);

            EmitFset(context, op.FComp, op.Bop, srcA, srcB, op.SrcPred, op.SrcPredInv, op.Dest, op.AbsA, op.AbsB, op.NegA, op.NegB, op.BVal, op.WriteCC, ftz: op.Ftz);
        }

        public static void FsetC(EmitterContext context)
        {
            InstFsetC op = context.GetOp<InstFsetC>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);

            EmitFset(context, op.FComp, op.Bop, srcA, srcB, op.SrcPred, op.SrcPredInv, op.Dest, op.AbsA, op.AbsB, op.NegA, op.NegB, op.BVal, op.WriteCC, ftz: op.Ftz);
        }

        public static void FsetI(EmitterContext context)
        {
            InstFsetI op = context.GetOp<InstFsetI>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, Imm20ToFloat(op.Imm20));

            EmitFset(context, op.FComp, op.Bop, srcA, srcB, op.SrcPred, op.SrcPredInv, op.Dest, op.AbsA, op.AbsB, op.NegA, op.NegB, op.BVal, op.WriteCC, ftz: op.Ftz);
        }

        public static void FsetpR(EmitterContext context)
        {
            InstFsetpR op = context.GetOp<InstFsetpR>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcReg(context, op.SrcB);

            EmitFsetp(
                context,
                op.FComp,
                op.Bop,
                srcA,
                srcB,
                op.SrcPred,
                op.SrcPredInv,
                op.DestPred,
                op.DestPredInv,
                op.AbsA,
                op.AbsB,
                op.NegA,
                op.NegB,
                op.WriteCC,
                ftz: op.Ftz);
        }

        public static void FsetpI(EmitterContext context)
        {
            InstFsetpI op = context.GetOp<InstFsetpI>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcImm(context, Imm20ToFloat(op.Imm20));

            EmitFsetp(
                context,
                op.FComp,
                op.Bop,
                srcA,
                srcB,
                op.SrcPred,
                op.SrcPredInv,
                op.DestPred,
                op.DestPredInv,
                op.AbsA,
                op.AbsB,
                op.NegA,
                op.NegB,
                op.WriteCC,
                ftz: op.Ftz);
        }

        public static void FsetpC(EmitterContext context)
        {
            InstFsetpC op = context.GetOp<InstFsetpC>();

            Operand srcA = GetSrcReg(context, op.SrcA);
            Operand srcB = GetSrcCbuf(context, op.CbufSlot, op.CbufOffset);

            EmitFsetp(
                context,
                op.FComp,
                op.Bop,
                srcA,
                srcB,
                op.SrcPred,
                op.SrcPredInv,
                op.DestPred,
                op.DestPredInv,
                op.AbsA,
                op.AbsB,
                op.NegA,
                op.NegB,
                op.WriteCC,
                ftz: op.Ftz);
        }"""

FLOAT_CMP_EMIT_OLD = """        // RewindBox (adapt_shader_fixes_lean_compute_priority_and_launch_speed): omit per-instruction .FTZ bitcast expansion (SpirvNanScrub + NMin/NMax/NClamp avoid IR/Metal compile bloat).
        private static void EmitFcmp(EmitterContext context, FComp cmpOp, Operand srcA, Operand srcB, Operand srcC, int rd)
        {
            Operand cmpRes = GetFPComparison(context, cmpOp, srcC, ConstF(0));

            Operand res = context.ConditionalSelect(cmpRes, srcA, srcB);

            context.Copy(GetDest(rd), res);
        }

        private static void EmitFset(
            EmitterContext context,
            FComp cmpOp,
            BoolOp logicOp,
            Operand srcA,
            Operand srcB,
            int srcPred,
            bool srcPredInv,
            int rd,
            bool absoluteA,
            bool absoluteB,
            bool negateA,
            bool negateB,
            bool boolFloat,
            bool writeCC,
            bool isFP64 = false)
        {
            Instruction fpType = isFP64 ? Instruction.FP64 : Instruction.FP32;

            srcA = context.FPAbsNeg(srcA, absoluteA, negateA, fpType);
            srcB = context.FPAbsNeg(srcB, absoluteB, negateB, fpType);

            Operand res = GetFPComparison(context, cmpOp, srcA, srcB, fpType);
            Operand pred = GetPredicate(context, srcPred, srcPredInv);

            res = GetPredLogicalOp(context, logicOp, res, pred);

            Operand dest = GetDest(rd);

            if (boolFloat)
            {
                res = context.ConditionalSelect(res, ConstF(1), Const(0));

                context.Copy(dest, res);

                SetFPZnFlags(context, res, writeCC);
            }
            else
            {
                context.Copy(dest, res);

                SetZnFlags(context, res, writeCC, extended: false);
            }
        }

        private static void EmitFsetp(
            EmitterContext context,
            FComp cmpOp,
            BoolOp logicOp,
            Operand srcA,
            Operand srcB,
            int srcPred,
            bool srcPredInv,
            int destPred,
            int destPredInv,
            bool absoluteA,
            bool absoluteB,
            bool negateA,
            bool negateB,
            bool writeCC,
            bool isFP64 = false)
        {
            Instruction fpType = isFP64 ? Instruction.FP64 : Instruction.FP32;

            srcA = context.FPAbsNeg(srcA, absoluteA, negateA, fpType);
            srcB = context.FPAbsNeg(srcB, absoluteB, negateB, fpType);

            Operand p0Res = GetFPComparison(context, cmpOp, srcA, srcB, fpType);"""

FLOAT_CMP_EMIT_NEW = """        // RewindBox (adapt_nan_scrub_r11g11b10_isnan_ftz_set2_compact_and_hotpaths): targeted .FTZ denormal flush ONLY
        // when SpirvNanScrub.Enabled (Hogwarts Legacy only) and comparing against constant 0.0f/RZ, preventing denormals
        // from slipping past `denom != 0.0` guards into 1/denom -> Inf without universal IR/Metal bloat.
        private static void EmitFcmp(EmitterContext context, FComp cmpOp, Operand srcA, Operand srcB, Operand srcC, int rd, bool ftz = false)
        {
            if (ftz && Ryujinx.Graphics.Shader.CodeGen.Spirv.SpirvNanScrub.Enabled)
            {
                srcC = FlushDenormal(context, srcC);
            }

            Operand cmpRes = GetFPComparison(context, cmpOp, srcC, ConstF(0));

            Operand res = context.ConditionalSelect(cmpRes, srcA, srcB);

            context.Copy(GetDest(rd), res);
        }

        private static void EmitFset(
            EmitterContext context,
            FComp cmpOp,
            BoolOp logicOp,
            Operand srcA,
            Operand srcB,
            int srcPred,
            bool srcPredInv,
            int rd,
            bool absoluteA,
            bool absoluteB,
            bool negateA,
            bool negateB,
            bool boolFloat,
            bool writeCC,
            bool isFP64 = false,
            bool ftz = false)
        {
            Instruction fpType = isFP64 ? Instruction.FP64 : Instruction.FP32;

            srcA = context.FPAbsNeg(srcA, absoluteA, negateA, fpType);
            srcB = context.FPAbsNeg(srcB, absoluteB, negateB, fpType);

            if (!isFP64 && ftz && Ryujinx.Graphics.Shader.CodeGen.Spirv.SpirvNanScrub.Enabled)
            {
                if (IsZeroConstF32(srcB))
                {
                    srcA = FlushDenormal(context, srcA);
                }
                else if (IsZeroConstF32(srcA))
                {
                    srcB = FlushDenormal(context, srcB);
                }
            }

            Operand res = GetFPComparison(context, cmpOp, srcA, srcB, fpType);
            Operand pred = GetPredicate(context, srcPred, srcPredInv);

            res = GetPredLogicalOp(context, logicOp, res, pred);

            Operand dest = GetDest(rd);

            if (boolFloat)
            {
                res = context.ConditionalSelect(res, ConstF(1), Const(0));

                context.Copy(dest, res);

                SetFPZnFlags(context, res, writeCC);
            }
            else
            {
                context.Copy(dest, res);

                SetZnFlags(context, res, writeCC, extended: false);
            }
        }

        private static void EmitFsetp(
            EmitterContext context,
            FComp cmpOp,
            BoolOp logicOp,
            Operand srcA,
            Operand srcB,
            int srcPred,
            bool srcPredInv,
            int destPred,
            int destPredInv,
            bool absoluteA,
            bool absoluteB,
            bool negateA,
            bool negateB,
            bool writeCC,
            bool isFP64 = false,
            bool ftz = false)
        {
            Instruction fpType = isFP64 ? Instruction.FP64 : Instruction.FP32;

            srcA = context.FPAbsNeg(srcA, absoluteA, negateA, fpType);
            srcB = context.FPAbsNeg(srcB, absoluteB, negateB, fpType);

            if (!isFP64 && ftz && Ryujinx.Graphics.Shader.CodeGen.Spirv.SpirvNanScrub.Enabled)
            {
                if (IsZeroConstF32(srcB))
                {
                    srcA = FlushDenormal(context, srcA);
                }
                else if (IsZeroConstF32(srcA))
                {
                    srcB = FlushDenormal(context, srcB);
                }
            }

            Operand p0Res = GetFPComparison(context, cmpOp, srcA, srcB, fpType);"""

# 5. DiskCacheHostStorage.cs: bump NanScrubCodeGenVersionStep (Hogwarts-only retranslation; SSBU cache untouched)
DISK_CACHE_OLD = """        // RewindBox (adapt_nan_scrub): translations made with the NaN scrub are another code generation, so a cache
        // written without it is translated again once from the guest cache (and the reverse).
        private const uint NanScrubCodeGenVersionStep = 0x0001_0000;"""

DISK_CACHE_NEW = """        // RewindBox (adapt_nan_scrub, adapt_nan_scrub_r11g11b10_isnan_ftz_set2_compact_and_hotpaths): translations made
        // with the NaN scrub are another code generation, bumped to 0x0002_0000 for R11G11B10F clamp + bitcast IsNan +
        // zero-compare FTZ so ONLY the scrubbed title retranslates once from its guest cache (all other titles unchanged).
        private const uint NanScrubCodeGenVersionStep = 0x0002_0000;"""

# 6. DescriptorSetUpdater.cs: SetImage MarkImageDirty fix, Set 0 mirrored streaming fast path + single bypass check,
#    TryUpdateAndBindSet2ArrayCompact length relaxation
DSU_SETIMAGE_OLD = """        public void SetImage(int binding, Auto<DisposableImageView> image)
        {
            ref ImageRef iRef = ref _imageRefs[binding];
            ImageRef newRef = new(ShaderStage.Compute, null, image);
            bool changed = !iRef.Equals(newRef) || _bufferImageRefs[binding] != null;

            if (changed)
            {
                iRef = newRef;
                SignalDirty(DirtyFlags.Image);
            }
        }"""

DSU_SETIMAGE_NEW = """        public void SetImage(int binding, Auto<DisposableImageView> image)
        {
            ref ImageRef iRef = ref _imageRefs[binding];
            ImageRef newRef = new(ShaderStage.Compute, null, image);
            bool changed = !iRef.Equals(newRef) || _bufferImageRefs[binding] != null;

            if (changed)
            {
                iRef = newRef;
                _bufferImageRefs[binding] = null;
                _bufferImageVersions[binding] = 0;
                MarkImageDirty(binding);
                SignalDirty(DirtyFlags.Image);
            }
        }"""

DSU_SET0_FAST_OLD = """            bool allowPersistent = setIndex != PipelineBase.UniformSetIndex || !program.ShouldBypassPersistentUniform();

            // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): direct streaming Uniform
            // fast path for both single-segment (zero-copy) and multi-segment VS+FS graphics Set 0 (stackalloc <= 36 UBOs).
            if (setIndex == PipelineBase.UniformSetIndex && !allowPersistent && program.ShouldBypassWrittenUniform())"""

DSU_SET0_FAST_NEW = """            bool allowPersistent = setIndex != PipelineBase.UniformSetIndex || !program.ShouldBypassPersistentUniform();
            bool bypassWrittenUniform = setIndex == PipelineBase.UniformSetIndex && program.ShouldBypassWrittenUniform();

            // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap,
            // adapt_nan_scrub_r11g11b10_isnan_ftz_set2_compact_and_hotpaths): direct streaming Uniform fast path for both
            // single-segment (zero-copy) and multi-segment VS+FS graphics Set 0 (stackalloc <= 36 UBOs), including
            // mirrored UBO shaders already in WrittenSetCache bypass with no committed persistent Set 0 entries.
            if (bypassWrittenUniform && (!allowPersistent || !program.HasPersistentUniformEntries()))"""

DSU_SET0_BYPASS_OLD = """            else if (setIndex == PipelineBase.UniformSetIndex && program.ShouldBypassWrittenUniform())"""

DSU_SET0_BYPASS_NEW = """            else if (bypassWrittenUniform)"""

DSU_SET2_COMPACT_OLD = """                    if (segment.Type == ResourceType.BufferTexture ||
                        (uint)binding >= (uint)_textureArrayRefs.Length ||
                        _textureArrayRefs[binding].Array is not TextureArray ta ||
                        !ta.IsIncremental ||
                        ta.Length != count)
                    {
                        return false;
                    }"""

DSU_SET2_COMPACT_NEW = """                    if (segment.Type == ResourceType.BufferTexture ||
                        (uint)binding >= (uint)_textureArrayRefs.Length ||
                        _textureArrayRefs[binding].Array is not TextureArray ta ||
                        !ta.IsIncremental)
                    {
                        return false;
                    }"""

# 7. ShaderCollection.cs: HasPersistentUniformEntries() for Set 0 mirrored streaming bypass
SC_HAS_PERSIST_OLD = """        [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.AggressiveInlining)]
        internal bool ShouldBypassPersistentUniform()"""

SC_HAS_PERSIST_NEW = """        [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.AggressiveInlining)]
        internal bool HasPersistentUniformEntries()
        {
            PersistentSetCache[] caches = _persistentCaches;
            return caches != null && caches[PipelineBase.UniformSetIndex]?.Data != null;
        }

        [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.AggressiveInlining)]
        internal bool ShouldBypassPersistentUniform()"""

# 8. PipelineBase.cs: graphics-only dirtying + dynamic-stride CreatePipeline elision
PB_FIELDS_OLD = """        // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): superset mask of bound VB slots.
        private ulong _boundVertexBuffersMask;"""

PB_FIELDS_NEW = """        // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): superset mask of bound VB slots.
        private ulong _boundVertexBuffersMask;
        // RewindBox (adapt_nan_scrub_r11g11b10_isnan_ftz_set2_compact_and_hotpaths): per-binding max vertex attribute
        // byte end and used-binding mask so dynamic non-zero, non-truncated stride changes skip CreatePipeline on MoltenVK.
        private readonly ulong[] _vertexAttrMaxEnd = new ulong[Constants.MaxVertexBuffers + 1];
        private ulong _vertexAttrUsedBindingsMask;"""

PB_ADV_BLEND_OLD = """                if (vkBlend.ColorWriteMask == 0)
                {
                    _storedBlend[index] = vkBlend;

                    vkBlend = new PipelineColorBlendAttachmentState();
                }
            }

            SignalStateChange();
        }"""

PB_ADV_BLEND_NEW = """                if (vkBlend.ColorWriteMask == 0)
                {
                    _storedBlend[index] = vkBlend;

                    vkBlend = new PipelineColorBlendAttachmentState();
                }
            }

            SignalGraphicsStateChange();
        }"""

PB_DEPTH_CULL_OLD = """        public void SetDepthMode(DepthMode mode)
        {
            bool oldMode = _newState.DepthMode;
            _newState.DepthMode = mode == DepthMode.MinusOneToOne;
            if (_newState.DepthMode != oldMode)
            {
                SignalStateChange();
            }
        }

        public void SetDepthTest(DepthTestDescriptor depthTest)
        {
            // RewindBox (adapt_extended_dynamic_state): a dynamic state, the pipeline does not change.
            if (_dynamicDepthStencilCull)
            {
                SetDynamicDepthTest(depthTest.TestEnable, depthTest.WriteEnable, depthTest.Func.Convert());
                UpdatePassDepthStencil();

                return;
            }

            _newState.DepthTestEnable = depthTest.TestEnable;
            _newState.DepthWriteEnable = depthTest.WriteEnable;
            _newState.DepthCompareOp = depthTest.Func.Convert();

            UpdatePassDepthStencil();
            SignalStateChange();
        }

        public void SetFaceCulling(bool enable, Face face)
        {
            // RewindBox (adapt_extended_dynamic_state): a dynamic state, the pipeline does not change.
            if (_dynamicDepthStencilCull)
            {
                SetDynamicCullMode(enable ? face.Convert() : CullModeFlags.None);

                return;
            }

            _newState.CullMode = enable ? face.Convert() : CullModeFlags.None;
            SignalStateChange();
        }

        public void SetFrontFace(FrontFace frontFace)
        {
            // RewindBox (adapt_extended_dynamic_state): a dynamic state, the pipeline does not change.
            if (_dynamicDepthStencilCull)
            {
                SetDynamicFrontFace(frontFace.Convert());

                return;
            }

            _newState.FrontFace = frontFace.Convert();
            SignalStateChange();
        }"""

PB_DEPTH_CULL_NEW = """        public void SetDepthMode(DepthMode mode)
        {
            bool oldMode = _newState.DepthMode;
            _newState.DepthMode = mode == DepthMode.MinusOneToOne;
            if (_newState.DepthMode != oldMode)
            {
                SignalGraphicsStateChange();
            }
        }

        public void SetDepthTest(DepthTestDescriptor depthTest)
        {
            // RewindBox (adapt_extended_dynamic_state): a dynamic state, the pipeline does not change.
            if (_dynamicDepthStencilCull)
            {
                SetDynamicDepthTest(depthTest.TestEnable, depthTest.WriteEnable, depthTest.Func.Convert());
                UpdatePassDepthStencil();

                return;
            }

            Silk.NET.Vulkan.CompareOp compareOp = depthTest.Func.Convert();
            bool changed = _newState.DepthTestEnable != depthTest.TestEnable ||
                _newState.DepthWriteEnable != depthTest.WriteEnable ||
                _newState.DepthCompareOp != compareOp;
            _newState.DepthTestEnable = depthTest.TestEnable;
            _newState.DepthWriteEnable = depthTest.WriteEnable;
            _newState.DepthCompareOp = compareOp;

            UpdatePassDepthStencil();
            if (changed)
            {
                SignalGraphicsStateChange();
            }
        }

        public void SetFaceCulling(bool enable, Face face)
        {
            // RewindBox (adapt_extended_dynamic_state): a dynamic state, the pipeline does not change.
            if (_dynamicDepthStencilCull)
            {
                SetDynamicCullMode(enable ? face.Convert() : CullModeFlags.None);

                return;
            }

            CullModeFlags cullMode = enable ? face.Convert() : CullModeFlags.None;
            if (_newState.CullMode != cullMode)
            {
                _newState.CullMode = cullMode;
                SignalGraphicsStateChange();
            }
        }

        public void SetFrontFace(FrontFace frontFace)
        {
            // RewindBox (adapt_extended_dynamic_state): a dynamic state, the pipeline does not change.
            if (_dynamicDepthStencilCull)
            {
                SetDynamicFrontFace(frontFace.Convert());

                return;
            }

            Silk.NET.Vulkan.FrontFace vkFrontFace = frontFace.Convert();
            if (_newState.FrontFace != vkFrontFace)
            {
                _newState.FrontFace = vkFrontFace;
                SignalGraphicsStateChange();
            }
        }"""

PB_SETPROGRAM_OLD = """            else
            {
                PipelineShaderStageCreateInfo[] stages = internalProgram.GetInfos();

                _programStagesReady = true;
                _newState.StagesCount = (uint)stages.Length;
                stages.CopyTo(_newState.Stages.AsSpan()[..stages.Length]);
            }

            SignalStateChange();
        }"""

PB_SETPROGRAM_NEW = """            else
            {
                PipelineShaderStageCreateInfo[] stages = internalProgram.GetInfos();

                _programStagesReady = true;
                _newState.StagesCount = (uint)stages.Length;
                stages.CopyTo(_newState.Stages.AsSpan()[..stages.Length]);
            }

            if (internalProgram.IsCompute)
            {
                _computeStateDirty = true;
            }
            else
            {
                SignalGraphicsStateChange();
            }
        }"""

PB_SETRT_OLD = """        private void SetRenderTargetsInternal(Span<ITexture> colors, ITexture depthStencil, bool filterWriteMasked)
        {
            EndRenderPass();
            CreateFramebuffer(colors, depthStencil, filterWriteMasked);
            CreateRenderPass();
            SignalStateChange();
            SignalAttachmentChange();
        }"""

PB_SETRT_NEW = """        private void SetRenderTargetsInternal(Span<ITexture> colors, ITexture depthStencil, bool filterWriteMasked)
        {
            EndRenderPass();
            CreateFramebuffer(colors, depthStencil, filterWriteMasked);
            CreateRenderPass();
            SignalGraphicsStateChange();
            SignalAttachmentChange();
        }"""

PB_STENCIL_OLD = """            _newState.StencilTestEnable = stencilTest.TestEnable;
            _newState.StencilBackFailOp = stencilTest.BackSFail.Convert();
            _newState.StencilBackPassOp = stencilTest.BackDpPass.Convert();
            _newState.StencilBackDepthFailOp = stencilTest.BackDpFail.Convert();
            _newState.StencilBackCompareOp = stencilTest.BackFunc.Convert();
            _newState.StencilFrontFailOp = stencilTest.FrontSFail.Convert();
            _newState.StencilFrontPassOp = stencilTest.FrontDpPass.Convert();
            _newState.StencilFrontDepthFailOp = stencilTest.FrontDpFail.Convert();
            _newState.StencilFrontCompareOp = stencilTest.FrontFunc.Convert();

            UpdatePassDepthStencil();
            SignalStateChange();
        }"""

PB_STENCIL_NEW = """            Silk.NET.Vulkan.StencilOp backFail = stencilTest.BackSFail.Convert();
            Silk.NET.Vulkan.StencilOp backPass = stencilTest.BackDpPass.Convert();
            Silk.NET.Vulkan.StencilOp backDepthFail = stencilTest.BackDpFail.Convert();
            Silk.NET.Vulkan.CompareOp backCompare = stencilTest.BackFunc.Convert();
            Silk.NET.Vulkan.StencilOp frontFail = stencilTest.FrontSFail.Convert();
            Silk.NET.Vulkan.StencilOp frontPass = stencilTest.FrontDpPass.Convert();
            Silk.NET.Vulkan.StencilOp frontDepthFail = stencilTest.FrontDpFail.Convert();
            Silk.NET.Vulkan.CompareOp frontCompare = stencilTest.FrontFunc.Convert();

            bool changed = _newState.StencilTestEnable != stencilTest.TestEnable ||
                _newState.StencilBackFailOp != backFail ||
                _newState.StencilBackPassOp != backPass ||
                _newState.StencilBackDepthFailOp != backDepthFail ||
                _newState.StencilBackCompareOp != backCompare ||
                _newState.StencilFrontFailOp != frontFail ||
                _newState.StencilFrontPassOp != frontPass ||
                _newState.StencilFrontDepthFailOp != frontDepthFail ||
                _newState.StencilFrontCompareOp != frontCompare;

            _newState.StencilTestEnable = stencilTest.TestEnable;
            _newState.StencilBackFailOp = backFail;
            _newState.StencilBackPassOp = backPass;
            _newState.StencilBackDepthFailOp = backDepthFail;
            _newState.StencilBackCompareOp = backCompare;
            _newState.StencilFrontFailOp = frontFail;
            _newState.StencilFrontPassOp = frontPass;
            _newState.StencilFrontDepthFailOp = frontDepthFail;
            _newState.StencilFrontCompareOp = frontCompare;

            UpdatePassDepthStencil();
            if (changed)
            {
                SignalGraphicsStateChange();
            }
        }"""

PB_SETVATTR_OLD = """            int count = Math.Min(Constants.MaxVertexAttributes, vertexAttribs.Length);
            uint dirtyVbSizes = 0;
            bool changed = _newState.VertexAttributeDescriptionsCount != (uint)count;
            
            Span<VertexInputAttributeDescription> vertexAttributeDescriptionsSpan = _newState.Internal.VertexAttributeDescriptions.AsSpan();

            for (int i = 0; i < count; i++)
            {
                VertexAttribDescriptor attribute = vertexAttribs[i];
                int rawIndex = attribute.BufferIndex;
                int bufferIndex = attribute.IsZero ? 0 : rawIndex + 1;

                if (!attribute.IsZero)
                {
                    newVbScalarSizes[rawIndex] = Math.Max(newVbScalarSizes[rawIndex], attribute.Format.ScalarSize);
                    dirtyVbSizes |= 1u << rawIndex;
                }

                VertexInputAttributeDescription next = new(
                    (uint)i, (uint)bufferIndex, formatCapabilities.ConvertToVertexVkFormat(attribute.Format), (uint)attribute.Offset);
                VertexInputAttributeDescription prior = vertexAttributeDescriptionsSpan[i];
                changed |= prior.Location != next.Location || prior.Binding != next.Binding ||
                    prior.Format != next.Format || prior.Offset != next.Offset;
                vertexAttributeDescriptionsSpan[i] = next;
            }"""

PB_SETVATTR_NEW = """            int count = Math.Min(Constants.MaxVertexAttributes, vertexAttribs.Length);
            uint dirtyVbSizes = 0;
            bool changed = _newState.VertexAttributeDescriptionsCount != (uint)count;

            Array.Clear(_vertexAttrMaxEnd);
            _vertexAttrUsedBindingsMask = 0;

            Span<VertexInputAttributeDescription> vertexAttributeDescriptionsSpan = _newState.Internal.VertexAttributeDescriptions.AsSpan();

            for (int i = 0; i < count; i++)
            {
                VertexAttribDescriptor attribute = vertexAttribs[i];
                int rawIndex = attribute.BufferIndex;
                int bufferIndex = attribute.IsZero ? 0 : rawIndex + 1;

                if (!attribute.IsZero)
                {
                    newVbScalarSizes[rawIndex] = Math.Max(newVbScalarSizes[rawIndex], attribute.Format.ScalarSize);
                    dirtyVbSizes |= 1u << rawIndex;
                }

                VertexInputAttributeDescription next = new(
                    (uint)i, (uint)bufferIndex, formatCapabilities.ConvertToVertexVkFormat(attribute.Format), (uint)attribute.Offset);
                if ((uint)bufferIndex < (uint)_vertexAttrMaxEnd.Length)
                {
                    _vertexAttrUsedBindingsMask |= 1UL << bufferIndex;
                    ulong attrEnd = (ulong)next.Offset + (ulong)FormatTable.GetAttributeFormatSize(next.Format);
                    if (attrEnd > _vertexAttrMaxEnd[bufferIndex])
                    {
                        _vertexAttrMaxEnd[bufferIndex] = attrEnd;
                    }
                }
                VertexInputAttributeDescription prior = vertexAttributeDescriptionsSpan[i];
                changed |= prior.Location != next.Location || prior.Binding != next.Binding ||
                    prior.Format != next.Format || prior.Offset != next.Offset;
                vertexAttributeDescriptionsSpan[i] = next;
            }"""

PB_SETVB_OLD = """            BufferHandle lastHandle = default;
            Auto<DisposableBuffer> lastBuffer = null;
            bool isAmdHack = Gd.Vendor == Vendor.Amd && !Gd.IsMoltenVk;
            int alignedStrideDivisor = Math.Max((int)Gd.Capabilities.VertexBufferAlignment, FormatExtensions.MaxBufferFormatScalarSize);
            
            Span<VertexInputBindingDescription> vertexBindingDescriptionsSpan = _newState.Internal.VertexBindingDescriptions.AsSpan();

            for (int i = 0; i < count; i++)
            {
                VertexBufferDescriptor vertexBuffer = vertexBuffers[i];

                // TODO: Support divisor > 1
                VertexInputRate inputRate = vertexBuffer.Divisor != 0 ? VertexInputRate.Instance : VertexInputRate.Vertex;

                if (vertexBuffer.Buffer.Handle != BufferHandle.Null)
                {
                    Auto<DisposableBuffer> vb = (vertexBuffer.Buffer.Handle == lastHandle) ? lastBuffer :
                        Gd.BufferManager.GetBuffer(CommandBuffer, vertexBuffer.Buffer.Handle, false);

                    lastHandle = vertexBuffer.Buffer.Handle;
                    lastBuffer = vb;

                    if (vb != null)
                    {
                        int binding = i + 1;
                        int descriptorIndex = validCount++;
                        _boundVertexBuffersMask |= 1UL << binding;

                        ref VertexInputBindingDescription description = ref vertexBindingDescriptionsSpan[descriptorIndex];
                        pipelineChanged |= description.Binding != (uint)binding ||
                            description.Stride != (uint)vertexBuffer.Stride || description.InputRate != inputRate;
                        description = new VertexInputBindingDescription(
                            (uint)binding,
                            (uint)vertexBuffer.Stride,
                            inputRate);"""

PB_SETVB_NEW = """            BufferHandle lastHandle = default;
            Auto<DisposableBuffer> lastBuffer = null;
            bool isAmdHack = Gd.Vendor == Vendor.Amd && !Gd.IsMoltenVk;
            int alignedStrideDivisor = Math.Max((int)Gd.Capabilities.VertexBufferAlignment, FormatExtensions.MaxBufferFormatScalarSize);
            bool dynamicStrideCanonical = Gd.IsMoltenVk &&
                Gd.Capabilities.SupportsExtendedDynamicState &&
                EncodingPolicy.IncrementalArrayDescriptors &&
                !_newState.HasTessellationControlShader &&
                _newState.Topology != Silk.NET.Vulkan.PrimitiveTopology.PatchList;
            bool strideChangedDynamically = false;
            ulong boundBindingsMask = 1UL;

            Span<VertexInputBindingDescription> vertexBindingDescriptionsSpan = _newState.Internal.VertexBindingDescriptions.AsSpan();

            for (int i = 0; i < count; i++)
            {
                VertexBufferDescriptor vertexBuffer = vertexBuffers[i];

                // TODO: Support divisor > 1
                VertexInputRate inputRate = vertexBuffer.Divisor != 0 ? VertexInputRate.Instance : VertexInputRate.Vertex;

                if (vertexBuffer.Buffer.Handle != BufferHandle.Null)
                {
                    Auto<DisposableBuffer> vb = (vertexBuffer.Buffer.Handle == lastHandle) ? lastBuffer :
                        Gd.BufferManager.GetBuffer(CommandBuffer, vertexBuffer.Buffer.Handle, false);

                    lastHandle = vertexBuffer.Buffer.Handle;
                    lastBuffer = vb;

                    if (vb != null)
                    {
                        int binding = i + 1;
                        int descriptorIndex = validCount++;
                        ulong bindingMaskBit = 1UL << binding;
                        _boundVertexBuffersMask |= bindingMaskBit;
                        boundBindingsMask |= bindingMaskBit;

                        ref VertexInputBindingDescription description = ref vertexBindingDescriptionsSpan[descriptorIndex];
                        if (description.Binding != (uint)binding || description.InputRate != inputRate)
                        {
                            pipelineChanged = true;
                        }
                        else if (description.Stride != (uint)vertexBuffer.Stride)
                        {
                            ulong maxEnd = _vertexAttrMaxEnd[binding];
                            if (dynamicStrideCanonical &&
                                description.Stride != 0 &&
                                vertexBuffer.Stride != 0 &&
                                (ulong)description.Stride >= maxEnd &&
                                (ulong)vertexBuffer.Stride >= maxEnd)
                            {
                                strideChangedDynamically = true;
                            }
                            else
                            {
                                pipelineChanged = true;
                            }
                        }
                        description = new VertexInputBindingDescription(
                            (uint)binding,
                            (uint)vertexBuffer.Stride,
                            inputRate);"""

PB_SETVB_END_OLD = """            pipelineChanged |= _newState.VertexBindingDescriptionsCount != (uint)validCount;
            _newState.VertexBindingDescriptionsCount = (uint)validCount;
            if (pipelineChanged)
            {
                SignalGraphicsStateChange();
            }"""

PB_SETVB_END_NEW = """            if (strideChangedDynamically && (_vertexAttrUsedBindingsMask & ~boundBindingsMask) != 0)
            {
                pipelineChanged = true;
            }

            pipelineChanged |= _newState.VertexBindingDescriptionsCount != (uint)validCount;
            _newState.VertexBindingDescriptionsCount = (uint)validCount;
            if (pipelineChanged)
            {
                SignalGraphicsStateChange();
            }"""

# 10. BufferHolder.cs: skip redundant WaitForFences when isRented && !needsFlush already proved zero overlap
BH_SETDATA_OLD = """                // If the buffer is rented, take a little more time and check if the use overlaps this handle.
                bool needsFlush = isRented && _waitable.IsBufferRangeInUse(offset, dataSize, false);

                if (!needsFlush)
                {
                    if (_waitable.HasAnyFence)
                    {
                        WaitForFences(offset, dataSize);
                    }"""

BH_SETDATA_NEW = """                // If the buffer is rented, take a little more time and check if the use overlaps this handle.
                bool needsFlush = isRented && _waitable.IsBufferRangeInUse(offset, dataSize, false);

                if (!needsFlush)
                {
                    // RewindBox (adapt_nan_scrub_r11g11b10_isnan_ftz_set2_compact_and_hotpaths): when isRented is true
                    // and needsFlush is false, IsBufferRangeInUse already checked all 16 CBs and proved zero overlap.
                    if (!isRented && _waitable.HasAnyFence)
                    {
                        WaitForFences(offset, dataSize);
                    }"""

# 11. BufferUsageBitmap.cs: expose ReadCbMask for O(1) MultiFenceHolder filtering
BUB_MASK_OLD = """        private uint _readCbMask;
        private uint _writeCbMask;"""

BUB_MASK_NEW = """        private uint _readCbMask;
        private uint _writeCbMask;

        internal uint ReadCbMask => Volatile.Read(ref _readCbMask);"""

# 12. MultiFenceHolder.cs: intersect _fenceMask with ReadCbMask before zeroing stack buffers when size > 0
MFH_WAIT_OLD = """        private bool WaitForFencesImpl(Vk api, Device device, int offset, int size, bool hasTimeout, ulong timeout)
        {
            uint mask = Volatile.Read(ref _fenceMask);
            if (mask == 0)
            {
                return true;
            }"""

MFH_WAIT_NEW = """        private bool WaitForFencesImpl(Vk api, Device device, int offset, int size, bool hasTimeout, ulong timeout)
        {
            uint mask = Volatile.Read(ref _fenceMask);
            if (size != 0 && _bufferUsageBitmap != null)
            {
                mask &= _bufferUsageBitmap.ReadCbMask;
            }

            if (mask == 0)
            {
                return true;
            }"""

PATCHES = {
    SPIRV_GEN: [
        (SPIRV_GEN_OLD, SPIRV_GEN_NEW, 'SpirvNanScrub R11G11B10F/FP16 safe HDR clamp + EmitIsNanFP32'),
    ],
    SPIRV_INST: [
        (INST_IMAGE_OLD, INST_IMAGE_NEW, 'Instructions GenerateImageStore format-aware scrub'),
        (INST_ISNAN_OLD, INST_ISNAN_NEW, 'Instructions GenerateIsNan fast-math-immune FP32 NaN test'),
        (INST_PACK_HALF_OLD, INST_PACK_HALF_NEW, 'Instructions GeneratePackHalf2x16 scrubbed FP16 packing'),
    ],
    ALU_HELPER: [
        (ALU_HELPER_OLD, ALU_HELPER_NEW, 'InstEmitAluHelper IsZeroConstF32'),
    ],
    FLOAT_CMP: [
        (FLOAT_CMP_CALLS_OLD, FLOAT_CMP_CALLS_NEW, 'InstEmitFloatComparison pass op.Ftz to EmitFcmp/EmitFset/EmitFsetp'),
        (FLOAT_CMP_EMIT_OLD, FLOAT_CMP_EMIT_NEW, 'InstEmitFloatComparison Hogwarts-only zero-compare .FTZ flush'),
    ],
    DISK_CACHE: [
        (DISK_CACHE_OLD, DISK_CACHE_NEW, 'DiskCacheHostStorage bump NanScrubCodeGenVersionStep to 0x0002_0000'),
    ],
    DSU: [
        (DSU_SETIMAGE_OLD, DSU_SETIMAGE_NEW, 'DescriptorSetUpdater SetImage MarkImageDirty and clear bufferImage'),
        (DSU_SET0_FAST_OLD, DSU_SET0_FAST_NEW, 'DescriptorSetUpdater Set 0 mirrored streaming fast path + single bypass check'),
        (DSU_SET0_BYPASS_OLD, DSU_SET0_BYPASS_NEW, 'DescriptorSetUpdater reuse bypassWrittenUniform'),
        (DSU_SET2_COMPACT_OLD, DSU_SET2_COMPACT_NEW, 'DescriptorSetUpdater TryUpdateAndBindSet2ArrayCompact relax ta.Length == count'),
    ],
    SHADER_COLL: [
        (SC_HAS_PERSIST_OLD, SC_HAS_PERSIST_NEW, 'ShaderCollection HasPersistentUniformEntries'),
    ],
    PB: [
        (PB_FIELDS_OLD, PB_FIELDS_NEW, 'PipelineBase _vertexAttrMaxEnd and _vertexAttrUsedBindingsMask fields'),
        (PB_ADV_BLEND_OLD, PB_ADV_BLEND_NEW, 'PipelineBase SetBlendState(AdvancedBlendDescriptor) SignalGraphicsStateChange'),
        (PB_DEPTH_CULL_OLD, PB_DEPTH_CULL_NEW, 'PipelineBase SetDepth/Cull/FrontFace guarded SignalGraphicsStateChange'),
        (PB_SETPROGRAM_OLD, PB_SETPROGRAM_NEW, 'PipelineBase SetProgram stage-specific dirtying'),
        (PB_SETRT_OLD, PB_SETRT_NEW, 'PipelineBase SetRenderTargetsInternal SignalGraphicsStateChange'),
        (PB_STENCIL_OLD, PB_STENCIL_NEW, 'PipelineBase SetStencilTest guarded SignalGraphicsStateChange'),
        (PB_SETVATTR_OLD, PB_SETVATTR_NEW, 'PipelineBase SetVertexAttribs track per-binding max end and used mask'),
        (PB_SETVB_OLD, PB_SETVB_NEW, 'PipelineBase SetVertexBuffers dynamic-stride pipeline elision'),
        (PB_SETVB_END_OLD, PB_SETVB_END_NEW, 'PipelineBase SetVertexBuffers verify used bindings bound for dynamic stride'),
    ],
    BH: [
        (BH_SETDATA_OLD, BH_SETDATA_NEW, 'BufferHolder SetData skip redundant WaitForFences when isRented && !needsFlush'),
    ],
    BUB: [
        (BUB_MASK_OLD, BUB_MASK_NEW, 'BufferUsageBitmap ReadCbMask property'),
    ],
    MFH: [
        (MFH_WAIT_OLD, MFH_WAIT_NEW, 'MultiFenceHolder WaitForFencesImpl ReadCbMask pre-filter'),
    ],
}


def apply(source):
    source = Path(source)
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != expected:
            raise RuntimeError(
                f'adapt_nan_scrub_r11g11b10_isnan_ftz_set2_compact_and_hotpaths: baseline drift in {rel}: '
                f'expected {expected}, got {actual}'
            )
    for rel, edits in PATCHES.items():
        path = source / rel
        text = path.read_text(encoding='utf-8')
        for old, new, label in edits:
            text = _replace_once(text, old, new, f'{rel}: {label}')
        path.write_text(text, encoding='utf-8', newline='\n')
    return [source / rel for rel in BASELINE]


def _reverse(source):
    source = Path(source)
    for rel, edits in PATCHES.items():
        path = source / rel
        text = path.read_text(encoding='utf-8')
        for old, new, label in reversed(edits):
            text = _replace_once(text, new, old, f'reverse {rel}: {label}')
        path.write_text(text, encoding='utf-8', newline='\n')
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != expected:
            raise RuntimeError(
                f'adapt_nan_scrub_r11g11b10_isnan_ftz_set2_compact_and_hotpaths: reverse drift in {rel}: '
                f'expected {expected}, got {actual}'
            )
    return [source / rel for rel in BASELINE]
