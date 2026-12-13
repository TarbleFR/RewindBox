// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
// Real Apple GPU probe (macOS/Apple Silicon) exercising Phases 0-4 of libRewindBoxMetalRhi.

#include "melonx_metal_rhi.h"

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <vector>

namespace {

#define CHECK(cond, msg)                                                                           \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            std::fprintf(stderr, "[rbx_metal_rhi_probe] FAIL line %d: %s\n", __LINE__, (msg));   \
            return 1;                                                                              \
        }                                                                                          \
    } while (0)

struct SpirvBuilder {
    std::vector<uint32_t> body;
    uint32_t nextId = 1;

    uint32_t id() { return nextId++; }

    void pushOp(uint16_t opcode, std::initializer_list<uint32_t> operands) {
        uint32_t wordCount = static_cast<uint32_t>(1 + operands.size());
        body.push_back((wordCount << 16) | opcode);
        for (uint32_t w : operands) {
            body.push_back(w);
        }
    }

    void pushOpWords(uint16_t opcode, const std::vector<uint32_t> &operands) {
        uint32_t wordCount = static_cast<uint32_t>(1 + operands.size());
        body.push_back((wordCount << 16) | opcode);
        body.insert(body.end(), operands.begin(), operands.end());
    }

    void pushEntryPoint(uint32_t execModel, uint32_t fn, const char *name, std::initializer_list<uint32_t> iface) {
        std::vector<uint32_t> ops;
        ops.push_back(execModel);
        ops.push_back(fn);
        size_t len = std::strlen(name) + 1;
        size_t words = (len + 3) / 4;
        for (size_t i = 0; i < words; i++) {
            uint32_t w = 0;
            for (size_t b = 0; b < 4; b++) {
                size_t idx = i * 4 + b;
                uint8_t c = idx < len ? static_cast<uint8_t>(name[idx]) : 0u;
                w |= static_cast<uint32_t>(c) << (b * 8);
            }
            ops.push_back(w);
        }
        for (uint32_t v : iface) {
            ops.push_back(v);
        }
        pushOpWords(15, ops); // OpEntryPoint
    }

    std::vector<uint32_t> finish() const {
        std::vector<uint32_t> out;
        out.reserve(5 + body.size());
        out.push_back(0x07230203u); // Magic
        out.push_back(0x00010000u); // SPIR-V 1.0
        out.push_back(0u);
        out.push_back(nextId);
        out.push_back(0u);
        out.insert(out.end(), body.begin(), body.end());
        return out;
    }
};

std::vector<uint32_t> BuildFullscreenTriangleVertexSpirv() {
    SpirvBuilder b;
    uint32_t fnMain = b.id();
    uint32_t varVtxIdx = b.id();
    uint32_t varOutBlock = b.id();
    uint32_t tVoid = b.id();
    uint32_t tFn = b.id();
    uint32_t tInt = b.id();
    uint32_t tFloat = b.id();
    uint32_t tBool = b.id();
    uint32_t tVec4 = b.id();
    uint32_t tPerVertex = b.id();
    uint32_t ptrInInt = b.id();
    uint32_t ptrOutBlock = b.id();
    uint32_t ptrOutVec4 = b.id();
    uint32_t cInt0 = b.id();
    uint32_t cInt1 = b.id();
    uint32_t cInt2 = b.id();
    uint32_t cNeg1 = b.id();
    uint32_t cPos3 = b.id();
    uint32_t cZero = b.id();
    uint32_t cOne = b.id();
    uint32_t lbl = b.id();
    uint32_t idxVal = b.id();
    uint32_t cmp1 = b.id();
    uint32_t cmp2 = b.id();
    uint32_t xVal = b.id();
    uint32_t yVal = b.id();
    uint32_t posVec = b.id();
    uint32_t posPtr = b.id();

    auto fbits = [](float f) {
        uint32_t u = 0;
        std::memcpy(&u, &f, sizeof(u));
        return u;
    };

    b.pushOp(17, {1}); // OpCapability Shader
    b.pushOp(14, {0, 1}); // OpMemoryModel Logical GLSL450
    b.pushEntryPoint(0, fnMain, "main", {varVtxIdx, varOutBlock}); // Vertex = 0
    b.pushOp(71, {varVtxIdx, 11, 42}); // BuiltIn VertexIndex
    b.pushOp(71, {tPerVertex, 2});     // OpDecorate Block
    b.pushOp(72, {tPerVertex, 0, 11, 0}); // OpMemberDecorate member 0 BuiltIn Position

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(21, {tInt, 32, 1});
    b.pushOp(22, {tFloat, 32});
    b.pushOp(20, {tBool});
    b.pushOp(23, {tVec4, tFloat, 4});
    b.pushOp(30, {tPerVertex, tVec4});
    b.pushOp(32, {ptrInInt, 1, tInt});       // StorageClass Input = 1
    b.pushOp(32, {ptrOutBlock, 3, tPerVertex}); // StorageClass Output = 3
    b.pushOp(32, {ptrOutVec4, 3, tVec4});

    b.pushOp(43, {tInt, cInt0, 0});
    b.pushOp(43, {tInt, cInt1, 1});
    b.pushOp(43, {tInt, cInt2, 2});
    b.pushOp(43, {tFloat, cNeg1, fbits(-1.0f)});
    b.pushOp(43, {tFloat, cPos3, fbits(3.0f)});
    b.pushOp(43, {tFloat, cZero, fbits(0.0f)});
    b.pushOp(43, {tFloat, cOne, fbits(1.0f)});

    b.pushOp(59, {ptrInInt, varVtxIdx, 1});
    b.pushOp(59, {ptrOutBlock, varOutBlock, 3});

    b.pushOp(54, {tVoid, fnMain, 0, tFn});
    b.pushOp(248, {lbl});
    b.pushOp(61, {tInt, idxVal, varVtxIdx});
    b.pushOp(170, {tBool, cmp1, idxVal, cInt1});
    b.pushOp(169, {tFloat, xVal, cmp1, cPos3, cNeg1});
    b.pushOp(170, {tBool, cmp2, idxVal, cInt2});
    b.pushOp(169, {tFloat, yVal, cmp2, cPos3, cNeg1});
    b.pushOp(80, {tVec4, posVec, xVal, yVal, cZero, cOne}); // OpCompositeConstruct
    b.pushOp(65, {ptrOutVec4, posPtr, varOutBlock, cInt0}); // OpAccessChain gl_Position
    b.pushOp(62, {posPtr, posVec});
    b.pushOp(253, {});
    b.pushOp(56, {});

    return b.finish();
}

std::vector<uint32_t> BuildSolidColorFragmentSpirv() {
    SpirvBuilder b;
    uint32_t fnMain = b.id();
    uint32_t varOut = b.id();
    uint32_t tVoid = b.id();
    uint32_t tFn = b.id();
    uint32_t tFloat = b.id();
    uint32_t tVec4 = b.id();
    uint32_t ptrOutVec4 = b.id();
    uint32_t cR = b.id();
    uint32_t cG = b.id();
    uint32_t cB = b.id();
    uint32_t cA = b.id();
    uint32_t cColor = b.id();
    uint32_t lbl = b.id();

    auto fbits = [](float f) {
        uint32_t u = 0;
        std::memcpy(&u, &f, sizeof(u));
        return u;
    };

    b.pushOp(17, {1}); // OpCapability Shader
    b.pushOp(14, {0, 1}); // OpMemoryModel Logical GLSL450
    b.pushEntryPoint(4, fnMain, "main", {varOut}); // Fragment = 4
    b.pushOp(16, {fnMain, 7}); // ExecutionMode OriginUpperLeft
    b.pushOp(71, {varOut, 30, 0}); // Location 0

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(22, {tFloat, 32});
    b.pushOp(23, {tVec4, tFloat, 4});
    b.pushOp(32, {ptrOutVec4, 3, tVec4});

    b.pushOp(43, {tFloat, cR, fbits(0.25f)});
    b.pushOp(43, {tFloat, cG, fbits(0.50f)});
    b.pushOp(43, {tFloat, cB, fbits(0.75f)});
    b.pushOp(43, {tFloat, cA, fbits(1.00f)});
    b.pushOp(44, {tVec4, cColor, cR, cG, cB, cA}); // OpConstantComposite

    b.pushOp(59, {ptrOutVec4, varOut, 3});

    b.pushOp(54, {tVoid, fnMain, 0, tFn});
    b.pushOp(248, {lbl});
    b.pushOp(62, {varOut, cColor});
    b.pushOp(253, {});
    b.pushOp(56, {});

    return b.finish();
}

std::vector<uint32_t> BuildComputeWriteSpirv() {
    SpirvBuilder b;
    uint32_t fnMain = b.id();
    uint32_t varGid = b.id();
    uint32_t varSsbo = b.id();
    uint32_t tVoid = b.id();
    uint32_t tFn = b.id();
    uint32_t tUint = b.id();
    uint32_t tInt = b.id();
    uint32_t tUVec3 = b.id();
    uint32_t tRtArr = b.id();
    uint32_t tBlock = b.id();
    uint32_t ptrBlock = b.id();
    uint32_t ptrElem = b.id();
    uint32_t ptrInUVec3 = b.id();
    uint32_t cInt0 = b.id();
    uint32_t cUint100 = b.id();
    uint32_t lbl = b.id();
    uint32_t gidVec = b.id();
    uint32_t gidX = b.id();
    uint32_t valOut = b.id();
    uint32_t elemPtr = b.id();

    b.pushOp(17, {1}); // OpCapability Shader
    b.pushOp(14, {0, 1}); // OpMemoryModel Logical GLSL450
    b.pushEntryPoint(5, fnMain, "main", {varGid, varSsbo}); // GLCompute = 5
    b.pushOp(16, {fnMain, 17, 8, 1, 1}); // LocalSize 8 1 1

    b.pushOp(71, {varGid, 11, 28}); // BuiltIn GlobalInvocationId
    b.pushOp(71, {tRtArr, 6, 4});   // ArrayStride 4
    b.pushOp(71, {tBlock, 3});      // BufferBlock
    b.pushOp(72, {tBlock, 0, 35, 0}); // MemberDecorate Offset 0
    b.pushOp(71, {varSsbo, 34, 1}); // DescriptorSet 1
    b.pushOp(71, {varSsbo, 33, 0}); // Binding 0

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(21, {tUint, 32, 0});
    b.pushOp(21, {tInt, 32, 1});
    b.pushOp(23, {tUVec3, tUint, 3});
    b.pushOp(29, {tRtArr, tUint});
    b.pushOp(30, {tBlock, tRtArr});
    b.pushOp(32, {ptrBlock, 2, tBlock}); // StorageClass Uniform = 2
    b.pushOp(32, {ptrElem, 2, tUint});
    b.pushOp(32, {ptrInUVec3, 1, tUVec3});

    b.pushOp(43, {tInt, cInt0, 0});
    b.pushOp(43, {tUint, cUint100, 100});

    b.pushOp(59, {ptrInUVec3, varGid, 1});
    b.pushOp(59, {ptrBlock, varSsbo, 2});

    b.pushOp(54, {tVoid, fnMain, 0, tFn});
    b.pushOp(248, {lbl});
    b.pushOp(61, {tUVec3, gidVec, varGid});
    b.pushOp(81, {tUint, gidX, gidVec, 0}); // OpCompositeExtract .x
    b.pushOp(128, {tUint, valOut, gidX, cUint100}); // OpIAdd
    b.pushOp(65, {ptrElem, elemPtr, varSsbo, cInt0, gidX}); // OpAccessChain
    b.pushOp(62, {elemPtr, valOut});
    b.pushOp(253, {});
    b.pushOp(56, {});

    return b.finish();
}

} // namespace

int main() {
    CHECK(rbx_metal_abi_version() == RBX_METAL_RHI_ABI_VERSION, "ABI version must be 2");

    rbx_metal_device_t dev = 0;
    rbx_metal_caps_t caps{};
    CHECK(rbx_metal_device_create(nullptr, &dev, &caps) == RBX_METAL_OK && dev != 0, "Device creation failed");
    CHECK(caps.abi_version == RBX_METAL_RHI_ABI_VERSION, "Caps ABI mismatch");

    // 1. Unified zero-copy + BufferFill + TextureCopy + BlitScaled + CreateView + FromBuffer
    void *alignedMem = nullptr;
    size_t pageSize = caps.page_size_bytes ? caps.page_size_bytes : 16384u;
    size_t alignedSize = pageSize * 4u;
    CHECK(posix_memalign(&alignedMem, pageSize, alignedSize) == 0 && alignedMem != nullptr, "posix_memalign failed");
    std::memset(alignedMem, 0x3A, alignedSize);

    rbx_metal_buffer_t unifiedBuf = 0;
    CHECK(rbx_metal_buffer_create_unified_nocopy(
              dev, alignedMem, alignedSize, RBX_METAL_BUF_STORAGE | RBX_METAL_BUF_VERTEX,
              nullptr, nullptr, &unifiedBuf) == RBX_METAL_OK && unifiedBuf != 0,
          "Unified zero-copy buffer failed");

    rbx_metal_buffer_t sharedBuf = 0;
    CHECK(rbx_metal_buffer_create(dev, 4096, RBX_METAL_STORAGE_SHARED,
                                  RBX_METAL_BUF_STORAGE | RBX_METAL_BUF_INDEX, 1, &sharedBuf) == RBX_METAL_OK,
          "Shared buffer failed");
    CHECK(rbx_metal_buffer_fill(dev, sharedBuf, 0, 256, 0xCAFEBABEu) == RBX_METAL_OK, "buffer_fill failed");

    uint32_t readBackWord = 0;
    CHECK(rbx_metal_buffer_read(dev, sharedBuf, 64, &readBackWord, sizeof(readBackWord)) == RBX_METAL_OK,
          "buffer_read after fill failed");
    CHECK(readBackWord == 0xCAFEBABEu, "buffer_fill value mismatch");

    // Create textures (render target + copy dst + blit dst + memoryless depth)
    rbx_metal_texture_desc_t rtDesc{};
    rtDesc.width = 64;
    rtDesc.height = 64;
    rtDesc.depth_or_layers = 1;
    rtDesc.mip_levels = 1;
    rtDesc.sample_count = 1;
    rtDesc.texture_type = RBX_METAL_TEX_2D;
    rtDesc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
    rtDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ | RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_SHADER_WRITE;
    rtDesc.storage_hint = RBX_METAL_STORAGE_PRIVATE;

    rbx_metal_texture_t rtTex = 0, copyTex = 0, blitTex = 0;
    CHECK(rbx_metal_texture_create(dev, &rtDesc, &rtTex, nullptr) == RBX_METAL_OK && rtTex != 0, "RT create failed");
    CHECK(rbx_metal_texture_create(dev, &rtDesc, &copyTex, nullptr) == RBX_METAL_OK && copyTex != 0, "copyTex create failed");

    rbx_metal_texture_desc_t blitDesc = rtDesc;
    blitDesc.width = 32;
    blitDesc.height = 32;
    CHECK(rbx_metal_texture_create(dev, &blitDesc, &blitTex, nullptr) == RBX_METAL_OK && blitTex != 0, "blitTex create failed");

    rbx_metal_texture_desc_t mlDesc = rtDesc;
    mlDesc.pixel_format = RBX_METAL_FMT_D32_FLOAT;
    mlDesc.usage = RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_TRANSIENT_RT;
    mlDesc.storage_hint = RBX_METAL_STORAGE_MEMORYLESS;
    rbx_metal_texture_t mlDepth = 0;
    uint32_t mlEff = 0;
    CHECK(rbx_metal_texture_create(dev, &mlDesc, &mlDepth, &mlEff) == RBX_METAL_OK && mlDepth != 0, "Memoryless depth failed");

    // 2. SPIRV-Cross VS/FS + Render Pipeline + Occlusion Query + Draw + Readback
    std::vector<uint32_t> vsSpv = BuildFullscreenTriangleVertexSpirv();
    std::vector<uint32_t> fsSpv = BuildSolidColorFragmentSpirv();
    std::vector<uint32_t> csSpv = BuildComputeWriteSpirv();

    char errBuf[512]{};
    rbx_metal_shader_t vs = 0, fs = 0, cs = 0;
    rbx_metal_shader_compile_desc_t vsDesc{};
    vsDesc.spirv_bytes = vsSpv.data();
    vsDesc.entry_point = "main";
    vsDesc.spirv_byte_length = static_cast<uint32_t>(vsSpv.size() * 4);
    vsDesc.stage = RBX_METAL_STAGE_VERTEX;
    vsDesc.allow_discrete_sets_0_to_3 = 1;
    CHECK(rbx_metal_shader_create_spirv(dev, &vsDesc, &vs, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);

    rbx_metal_shader_compile_desc_t fsDesc = vsDesc;
    fsDesc.spirv_bytes = fsSpv.data();
    fsDesc.spirv_byte_length = static_cast<uint32_t>(fsSpv.size() * 4);
    fsDesc.stage = RBX_METAL_STAGE_FRAGMENT;
    fsDesc.precise_math = 1;
    CHECK(rbx_metal_shader_create_spirv(dev, &fsDesc, &fs, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);

    rbx_metal_shader_compile_desc_t csDesc = vsDesc;
    csDesc.spirv_bytes = csSpv.data();
    csDesc.spirv_byte_length = static_cast<uint32_t>(csSpv.size() * 4);
    csDesc.stage = RBX_METAL_STAGE_COMPUTE;
    CHECK(rbx_metal_shader_create_spirv(dev, &csDesc, &cs, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);

    rbx_metal_shader_binding_t csBindings[16]{};
    uint32_t csBindCount = 0, firstVb = 0;
    uint8_t needsBufSizes = 0;
    CHECK(rbx_metal_shader_get_bindings(dev, cs, csBindings, 16, &csBindCount, &firstVb, &needsBufSizes) == RBX_METAL_OK,
          "get_bindings failed");
    CHECK(csBindCount == 1 && csBindings[0].kind == RBX_METAL_BIND_SSBO, "Compute SSBO binding reflection mismatch");

    // 3. BinaryArchive serialize -> reopen -> hit
    std::string archivePath = (std::filesystem::temp_directory_path() / "rbx_probe_archive.mtlarchive").string();
    std::filesystem::remove(archivePath);
    rbx_metal_archive_t archive = 0;
    CHECK(rbx_metal_archive_open(dev, archivePath.c_str(), &archive) == RBX_METAL_OK && archive != 0, "Archive open failed");

    rbx_metal_render_pipeline_desc_t psoDesc{};
    psoDesc.vertex_shader = vs;
    psoDesc.fragment_shader = fs;
    psoDesc.binary_archive = archive;
    psoDesc.color_formats[0] = RBX_METAL_FMT_RGBA8_UNORM;
    psoDesc.blends[0].write_mask = 0xFu;
    psoDesc.color_count = 1;
    psoDesc.sample_count = 1;
    psoDesc.topology_class = RBX_METAL_TOPO_CLASS_TRIANGLE;
    psoDesc.rasterization_enabled = 1;

    rbx_metal_pipeline_t renderPso = 0;
    CHECK(rbx_metal_render_pipeline_create(dev, &psoDesc, &renderPso, errBuf, sizeof(errBuf)) == RBX_METAL_OK && renderPso != 0,
          errBuf);

    CHECK(rbx_metal_archive_serialize(dev, archive, archivePath.c_str()) == RBX_METAL_OK, "Archive serialize failed");
    rbx_metal_pipeline_destroy(dev, renderPso);
    rbx_metal_archive_destroy(dev, archive);
    renderPso = 0;
    archive = 0;

    CHECK(rbx_metal_archive_open(dev, archivePath.c_str(), &archive) == RBX_METAL_OK && archive != 0, "Archive reopen failed");
    psoDesc.binary_archive = archive;
    CHECK(rbx_metal_render_pipeline_create(dev, &psoDesc, &renderPso, errBuf, sizeof(errBuf)) == RBX_METAL_OK && renderPso != 0,
          "Render pipeline reopen failed");

    // Render pass + Occlusion Query + Fullscreen triangle draw
    rbx_metal_query_t occQuery = 0;
    CHECK(rbx_metal_query_create(dev, &occQuery) == RBX_METAL_OK, "query_create failed");
    CHECK(rbx_metal_query_begin(dev, occQuery) == RBX_METAL_OK, "query_begin failed");

    rbx_metal_render_pass_desc_t passDesc{};
    passDesc.color_count = 1;
    passDesc.colors[0].texture = rtTex;
    passDesc.colors[0].load_action = 1;  // Clear
    passDesc.colors[0].store_action = 0; // Store
    passDesc.render_width = 64;
    passDesc.render_height = 64;
    passDesc.visibility_buffer_enabled = 1;
    CHECK(rbx_metal_cmd_begin_render_pass(dev, &passDesc) == RBX_METAL_OK, "begin_render_pass failed");
    CHECK(rbx_metal_cmd_set_render_pipeline(dev, renderPso) == RBX_METAL_OK, "set_render_pipeline failed");

    rbx_metal_viewport_t vp{0.f, 0.f, 64.f, 64.f, 0.f, 1.f};
    rbx_metal_scissor_t sc{0u, 0u, 64u, 64u};
    CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "set_viewports failed");
    CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "set_scissors failed");
    CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "cmd_draw failed");
    CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "end_render_pass failed");
    CHECK(rbx_metal_query_end(dev, occQuery) == RBX_METAL_OK, "query_end failed");

    // TextureCopy + TextureBlitScaled
    CHECK(rbx_metal_texture_copy(dev, rtTex, 0, 0, 0, 0, 0, copyTex, 0, 0, 0, 0, 0, 64, 64, 1) == RBX_METAL_OK,
          "texture_copy failed");
    CHECK(rbx_metal_texture_blit_scaled(dev, copyTex, 0, 0, 0.f, 0.f, 1.f, 1.f,
                                        blitTex, 0, 0, 0.f, 0.f, 1.f, 1.f, 1) == RBX_METAL_OK,
          "texture_blit_scaled failed");

    std::vector<uint8_t> pixels(32u * 32u * 4u, 0u);
    CHECK(rbx_metal_texture_readback_2d(dev, blitTex, 0, 0, 32, 32, 32u * 4u, pixels.data(), pixels.size()) == RBX_METAL_OK,
          "texture_readback_2d failed");
    // Expected ~(64, 128, 191, 255)
    if (std::abs(int(pixels[0]) - 64) > 2 || std::abs(int(pixels[1]) - 128) > 2 ||
        std::abs(int(pixels[2]) - 191) > 2 || pixels[3] != 255) {
        std::fprintf(stderr, "Rendered color got=(%u,%u,%u,%u)\n", pixels[0], pixels[1], pixels[2], pixels[3]);
    }
    CHECK(std::abs(int(pixels[0]) - 64) <= 2 && std::abs(int(pixels[1]) - 128) <= 2 &&
          std::abs(int(pixels[2]) - 191) <= 2 && pixels[3] == 255,
          "Rendered color readback mismatch");

    uint64_t samplesPassed = 0;
    uint8_t qReady = 0;
    CHECK(rbx_metal_query_read(dev, occQuery, 1, &samplesPassed, &qReady) == RBX_METAL_OK && qReady == 1,
          "query_read failed");
    CHECK(samplesPassed > 0, "Expected occlusion query samplesPassed > 0");
    rbx_metal_query_destroy(dev, occQuery);

    // 4. Compute Pipeline + Dispatch + Readback of 64 uint32_t
    rbx_metal_pipeline_t computePso = 0;
    CHECK(rbx_metal_compute_pipeline_create(dev, cs, archive, &computePso, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);
    CHECK(rbx_metal_cmd_set_compute_pipeline(dev, computePso) == RBX_METAL_OK, "set_compute_pipeline failed");
    CHECK(rbx_metal_cmd_bind_buffer(dev, RBX_METAL_STAGE_COMPUTE, csBindings[0].msl_slot, sharedBuf, 0, 4096) == RBX_METAL_OK,
          "bind SSBO failed");
    CHECK(rbx_metal_cmd_dispatch_compute(dev, 8, 1, 1, 0, 0, 0) == RBX_METAL_OK, "dispatch_compute failed");
    CHECK(rbx_metal_sync_signal(dev, 777, 1) == RBX_METAL_OK, "sync_signal failed");
    CHECK(rbx_metal_sync_wait(dev, 777) == RBX_METAL_OK, "sync_wait failed");
    CHECK(rbx_metal_sync_current(dev) >= 777, "sync_current mismatch");

    uint32_t csOut[64]{};
    CHECK(rbx_metal_buffer_read(dev, sharedBuf, 0, csOut, sizeof(csOut)) == RBX_METAL_OK, "CS buffer read failed");
    for (uint32_t i = 0; i < 64u; i++) {
        CHECK(csOut[i] == 100u + i, "Compute SSBO output mismatch");
    }

    // 5. TextureView, TextureFromBuffer (aligned & unaligned), Sampler, Tier 2 Bindless ResourceArray
    rbx_metal_texture_view_desc_t viewDesc{};
    viewDesc.source_texture = rtTex;
    viewDesc.texture_type = RBX_METAL_TEX_2D;
    viewDesc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
    viewDesc.level_count = 1;
    viewDesc.layer_count = 1;
    viewDesc.swizzle = {2, 3, 4, 5};
    rbx_metal_texture_t viewTex = 0;
    CHECK(rbx_metal_texture_create_view(dev, &viewDesc, &viewTex) == RBX_METAL_OK && viewTex != 0, "create_view failed");

    rbx_metal_texture_t bufTexAligned = 0, bufTexUnaligned = 0;
    CHECK(rbx_metal_texture_create_from_buffer(dev, sharedBuf, 0, 16, 16, 256, RBX_METAL_FMT_RGBA8_UNORM, &bufTexAligned) == RBX_METAL_OK,
          "texture_create_from_buffer aligned failed");
    CHECK(rbx_metal_texture_create_from_buffer(dev, sharedBuf, 4, 16, 16, 68, RBX_METAL_FMT_RGBA8_UNORM, &bufTexUnaligned) == RBX_METAL_OK,
          "texture_create_from_buffer unaligned fallback failed");

    rbx_metal_sampler_desc_t sDesc{1, 1, 2, 0, 0, 0, 7, 0, 4.0f, 0.0f, 1000.0f, 0};
    rbx_metal_sampler_t sampler = 0;
    CHECK(rbx_metal_sampler_create(dev, &sDesc, &sampler) == RBX_METAL_OK && sampler != 0, "sampler_create failed");

    rbx_metal_resource_array_t resArr = 0;
    CHECK(rbx_metal_resource_array_create(dev, 4, 0, 0, &resArr) == RBX_METAL_OK && resArr != 0, "resource_array_create failed");
    rbx_metal_texture_t arrTex[2] = {rtTex, viewTex};
    rbx_metal_sampler_t arrSamp[2] = {sampler, sampler};
    CHECK(rbx_metal_resource_array_set_textures(dev, resArr, 0, 2, arrTex) == RBX_METAL_OK, "set_textures failed");
    CHECK(rbx_metal_resource_array_set_samplers(dev, resArr, 0, 2, arrSamp) == RBX_METAL_OK, "set_samplers failed");

    rbx_metal_memory_stats_t stats{};
    CHECK(rbx_metal_get_memory_stats(dev, &stats) == RBX_METAL_OK, "get_memory_stats failed");
    CHECK(stats.shaders_compiled >= 3u && stats.draw_calls >= 1u && stats.compute_dispatches >= 1u,
          "Telemetry counters did not increment");

    char summary[512]{};
    CHECK(rbx_metal_format_memory_summary(dev, summary, sizeof(summary)) > 0, "format_memory_summary failed");
    std::printf("[rbx_metal_rhi_probe] PASS (%s): %s\n", caps.device_name, summary);

    rbx_metal_resource_array_destroy(dev, resArr);
    rbx_metal_sampler_destroy(dev, sampler);
    rbx_metal_texture_destroy(dev, bufTexAligned);
    rbx_metal_texture_destroy(dev, bufTexUnaligned);
    rbx_metal_texture_destroy(dev, viewTex);
    rbx_metal_pipeline_destroy(dev, computePso);
    rbx_metal_pipeline_destroy(dev, renderPso);
    rbx_metal_archive_destroy(dev, archive);
    std::filesystem::remove(archivePath);
    rbx_metal_shader_destroy(dev, cs);
    rbx_metal_shader_destroy(dev, fs);
    rbx_metal_shader_destroy(dev, vs);
    rbx_metal_texture_destroy(dev, mlDepth);
    rbx_metal_texture_destroy(dev, blitTex);
    rbx_metal_texture_destroy(dev, copyTex);
    rbx_metal_texture_destroy(dev, rtTex);
    rbx_metal_buffer_destroy(dev, sharedBuf);
    rbx_metal_buffer_destroy(dev, unifiedBuf);
    rbx_metal_device_destroy(dev);
    std::free(alignedMem);
    return 0;
}
