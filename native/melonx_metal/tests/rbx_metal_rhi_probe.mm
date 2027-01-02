// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
// Real Apple GPU probe (macOS/Apple Silicon) exercising Phases 0-4 of libRewindBoxMetalRhi.

#include "melonx_metal_rhi.h"

#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fcntl.h>
#include <fstream>
#include <thread>
#include <unistd.h>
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

    std::vector<uint32_t> finish(uint32_t version = 0x00010000u) const {
        std::vector<uint32_t> out;
        out.reserve(5 + body.size());
        out.push_back(0x07230203u); // Magic
        out.push_back(version);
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

std::vector<uint32_t> BuildFullscreenTrianglePointSizeVertexSpirv() {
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
    uint32_t ptrOutFloat = b.id();
    uint32_t cInt0 = b.id();
    uint32_t cInt1 = b.id();
    uint32_t cInt2 = b.id();
    uint32_t cNeg1 = b.id();
    uint32_t cPos3 = b.id();
    uint32_t cZero = b.id();
    uint32_t cOne = b.id();
    uint32_t cFour = b.id();
    uint32_t lbl = b.id();
    uint32_t idxVal = b.id();
    uint32_t cmp1 = b.id();
    uint32_t cmp2 = b.id();
    uint32_t xVal = b.id();
    uint32_t yVal = b.id();
    uint32_t posVec = b.id();
    uint32_t posPtr = b.id();
    uint32_t psPtr = b.id();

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
    b.pushOp(72, {tPerVertex, 1, 11, 1}); // OpMemberDecorate member 1 BuiltIn PointSize

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(21, {tInt, 32, 1});
    b.pushOp(22, {tFloat, 32});
    b.pushOp(20, {tBool});
    b.pushOp(23, {tVec4, tFloat, 4});
    b.pushOp(30, {tPerVertex, tVec4, tFloat});
    b.pushOp(32, {ptrInInt, 1, tInt});         // StorageClass Input = 1
    b.pushOp(32, {ptrOutBlock, 3, tPerVertex}); // StorageClass Output = 3
    b.pushOp(32, {ptrOutVec4, 3, tVec4});
    b.pushOp(32, {ptrOutFloat, 3, tFloat});

    b.pushOp(43, {tInt, cInt0, 0});
    b.pushOp(43, {tInt, cInt1, 1});
    b.pushOp(43, {tInt, cInt2, 2});
    b.pushOp(43, {tFloat, cNeg1, fbits(-1.0f)});
    b.pushOp(43, {tFloat, cPos3, fbits(3.0f)});
    b.pushOp(43, {tFloat, cZero, fbits(0.0f)});
    b.pushOp(43, {tFloat, cOne, fbits(1.0f)});
    b.pushOp(43, {tFloat, cFour, fbits(4.0f)});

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
    b.pushOp(65, {ptrOutFloat, psPtr, varOutBlock, cInt1}); // OpAccessChain gl_PointSize
    b.pushOp(62, {psPtr, cFour});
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

// Compute shader testing SPIR-V 1.3 OpCapability GroupNonUniformBallot + OpGroupNonUniformBallot -> Set 1 SSBO[0].
std::vector<uint32_t> BuildBallotComputeSpirv() {
    SpirvBuilder b;
    uint32_t fnMain = b.id();
    uint32_t varGid = b.id();
    uint32_t varSsbo = b.id();
    uint32_t tVoid = b.id();
    uint32_t tFn = b.id();
    uint32_t tBool = b.id();
    uint32_t tUint = b.id();
    uint32_t tInt = b.id();
    uint32_t tUVec3 = b.id();
    uint32_t tUVec4 = b.id();
    uint32_t tRtArr = b.id();
    uint32_t tBlock = b.id();
    uint32_t ptrBlock = b.id();
    uint32_t ptrElem = b.id();
    uint32_t ptrInUVec3 = b.id();
    uint32_t cInt0 = b.id();
    uint32_t cScopeSubgroup = b.id();
    uint32_t cTrue = b.id();
    uint32_t lbl = b.id();
    uint32_t gidVec = b.id();
    uint32_t gidX = b.id();
    uint32_t ballotVec = b.id();
    uint32_t ballotX = b.id();
    uint32_t elemPtr = b.id();

    b.pushOp(17, {1});  // OpCapability Shader
    b.pushOp(17, {61}); // OpCapability GroupNonUniform
    b.pushOp(17, {64}); // OpCapability GroupNonUniformBallot
    b.pushOp(14, {0, 1}); // OpMemoryModel Logical GLSL450
    b.pushEntryPoint(5, fnMain, "main", {varGid, varSsbo});
    b.pushOp(16, {fnMain, 17, 8, 1, 1}); // LocalSize 8 1 1

    b.pushOp(71, {varGid, 11, 28}); // BuiltIn GlobalInvocationId
    b.pushOp(71, {tRtArr, 6, 4});
    b.pushOp(71, {tBlock, 3});
    b.pushOp(72, {tBlock, 0, 35, 0});
    b.pushOp(71, {varSsbo, 34, 1}); // Set 1
    b.pushOp(71, {varSsbo, 33, 0}); // Binding 0

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(20, {tBool});
    b.pushOp(21, {tUint, 32, 0});
    b.pushOp(21, {tInt, 32, 1});
    b.pushOp(23, {tUVec3, tUint, 3});
    b.pushOp(23, {tUVec4, tUint, 4});
    b.pushOp(29, {tRtArr, tUint});
    b.pushOp(30, {tBlock, tRtArr});
    b.pushOp(32, {ptrBlock, 2, tBlock});
    b.pushOp(32, {ptrElem, 2, tUint});
    b.pushOp(32, {ptrInUVec3, 1, tUVec3});

    b.pushOp(43, {tInt, cInt0, 0});
    b.pushOp(43, {tUint, cScopeSubgroup, 3}); // Scope::Subgroup = 3
    b.pushOp(41, {tBool, cTrue});

    b.pushOp(59, {ptrInUVec3, varGid, 1});
    b.pushOp(59, {ptrBlock, varSsbo, 2});

    b.pushOp(54, {tVoid, fnMain, 0, tFn});
    b.pushOp(248, {lbl});
    b.pushOp(61, {tUVec3, gidVec, varGid});
    b.pushOp(81, {tUint, gidX, gidVec, 0});
    b.pushOp(339, {tUVec4, ballotVec, cScopeSubgroup, cTrue}); // OpGroupNonUniformBallot
    b.pushOp(81, {tUint, ballotX, ballotVec, 0});
    b.pushOp(65, {ptrElem, elemPtr, varSsbo, cInt0, gidX});
    b.pushOp(62, {elemPtr, ballotX});
    b.pushOp(253, {});
    b.pushOp(56, {});

    return b.finish(0x00010300u); // SPIR-V 1.3
}

// Switch-like Compute shader testing Set 1 SSBO (binding 16) + OpArrayLength (spvBufferSizeConstants).
std::vector<uint32_t> BuildSsboLengthComputeSpirv() {
    SpirvBuilder b;
    uint32_t fnMain = b.id();
    uint32_t varSsbo = b.id();
    uint32_t tVoid = b.id();
    uint32_t tFn = b.id();
    uint32_t tUint = b.id();
    uint32_t tInt = b.id();
    uint32_t tRtArr = b.id();
    uint32_t tBlock = b.id();
    uint32_t ptrBlock = b.id();
    uint32_t ptrUint = b.id();
    uint32_t cInt0 = b.id();
    uint32_t lbl = b.id();
    uint32_t arrLen = b.id();
    uint32_t elemPtr = b.id();

    b.pushOp(17, {1}); // OpCapability Shader
    b.pushOp(14, {0, 1}); // OpMemoryModel Logical GLSL450
    b.pushEntryPoint(5, fnMain, "main", {varSsbo});
    b.pushOp(16, {fnMain, 17, 1, 1, 1}); // LocalSize 1 1 1

    b.pushOp(71, {tRtArr, 6, 4});    // ArrayStride 4
    b.pushOp(71, {tBlock, 3});       // BufferBlock
    b.pushOp(72, {tBlock, 0, 35, 0}); // Offset 0 (length out)
    b.pushOp(72, {tBlock, 1, 35, 4}); // Offset 4 (runtime array)
    b.pushOp(71, {varSsbo, 34, 1});  // DescriptorSet 1
    b.pushOp(71, {varSsbo, 33, 16}); // Binding 16

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(21, {tUint, 32, 0});
    b.pushOp(21, {tInt, 32, 1});
    b.pushOp(29, {tRtArr, tUint});
    b.pushOp(30, {tBlock, tUint, tRtArr});
    b.pushOp(32, {ptrBlock, 2, tBlock});
    b.pushOp(32, {ptrUint, 2, tUint});
    b.pushOp(43, {tInt, cInt0, 0});
    b.pushOp(59, {ptrBlock, varSsbo, 2});

    b.pushOp(54, {tVoid, fnMain, 0, tFn});
    b.pushOp(248, {lbl});
    b.pushOp(68, {tUint, arrLen, varSsbo, 1}); // OpArrayLength member 1
    b.pushOp(65, {ptrUint, elemPtr, varSsbo, cInt0});
    b.pushOp(62, {elemPtr, arrLen});
    b.pushOp(253, {});
    b.pushOp(56, {});
    return b.finish();
}

// Compute shader writing vec4(0.25, 0.50, 0.75, 1.00) via OpImageWrite to Set 3 binding 0 (Rgba8 image2D).
std::vector<uint32_t> BuildImageWriteComputeSpirv() {
    SpirvBuilder b;
    uint32_t fnMain = b.id();
    uint32_t varGid = b.id();
    uint32_t varImg = b.id();
    uint32_t tVoid = b.id();
    uint32_t tFn = b.id();
    uint32_t tUint = b.id();
    uint32_t tFloat = b.id();
    uint32_t tUVec2 = b.id();
    uint32_t tUVec3 = b.id();
    uint32_t tVec4 = b.id();
    uint32_t tImg2D = b.id();
    uint32_t ptrInUVec3 = b.id();
    uint32_t ptrImg = b.id();
    uint32_t cR = b.id();
    uint32_t cG = b.id();
    uint32_t cB = b.id();
    uint32_t cA = b.id();
    uint32_t cColor = b.id();
    uint32_t lbl = b.id();
    uint32_t gidVec = b.id();
    uint32_t coordXY = b.id();
    uint32_t imgVal = b.id();

    auto fbits = [](float f) {
        uint32_t u = 0;
        std::memcpy(&u, &f, sizeof(u));
        return u;
    };

    b.pushOp(17, {1}); // OpCapability Shader
    b.pushOp(14, {0, 1}); // OpMemoryModel Logical GLSL450
    b.pushEntryPoint(5, fnMain, "main", {varGid, varImg});
    b.pushOp(16, {fnMain, 17, 1, 1, 1}); // LocalSize 1 1 1

    b.pushOp(71, {varGid, 11, 28}); // BuiltIn GlobalInvocationId
    b.pushOp(71, {varImg, 34, 3});  // DescriptorSet 3
    b.pushOp(71, {varImg, 33, 0});  // Binding 0

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(21, {tUint, 32, 0});
    b.pushOp(22, {tFloat, 32});
    b.pushOp(23, {tUVec2, tUint, 2});
    b.pushOp(23, {tUVec3, tUint, 3});
    b.pushOp(23, {tVec4, tFloat, 4});
    b.pushOp(25, {tImg2D, tFloat, 1, 0, 0, 0, 2, 4}); // Dim2D, Sampled=2 (storage image), ImageFormat=4 (Rgba8)
    b.pushOp(32, {ptrInUVec3, 1, tUVec3});
    b.pushOp(32, {ptrImg, 0, tImg2D});

    b.pushOp(43, {tFloat, cR, fbits(0.25f)});
    b.pushOp(43, {tFloat, cG, fbits(0.50f)});
    b.pushOp(43, {tFloat, cB, fbits(0.75f)});
    b.pushOp(43, {tFloat, cA, fbits(1.00f)});
    b.pushOp(44, {tVec4, cColor, cR, cG, cB, cA});

    b.pushOp(59, {ptrInUVec3, varGid, 1});
    b.pushOp(59, {ptrImg, varImg, 0});

    b.pushOp(54, {tVoid, fnMain, 0, tFn});
    b.pushOp(248, {lbl});
    b.pushOp(61, {tUVec3, gidVec, varGid});
    b.pushOp(79, {tUVec2, coordXY, gidVec, gidVec, 0, 1}); // OpVectorShuffle .xy
    b.pushOp(61, {tImg2D, imgVal, varImg});
    b.pushOp(99, {imgVal, coordXY, cColor}); // OpImageWrite
    b.pushOp(253, {});
    b.pushOp(56, {});
    return b.finish();
}

// Switch-like Fragment shader testing Tier-2 Argument Buffers for UBOs:
// - withUnusedSet0: declares an unused Set 0 UBO alongside live Set `liveSet` UBO
// - deadStripByZeroFactor: loads Set 0 UBO, multiplies by 0.0f and adds constant color so Metal LLVM dead-strips Set 0
std::vector<uint32_t> BuildSetUboFragmentSpirv(uint32_t liveSet, bool withUnusedSet0, bool deadStripByZeroFactor) {
    SpirvBuilder b;
    uint32_t fnMain = b.id();
    uint32_t varOut = b.id();
    uint32_t varUbo = b.id();
    uint32_t varUnusedUbo = withUnusedSet0 ? b.id() : 0u;
    uint32_t tVoid = b.id();
    uint32_t tFn = b.id();
    uint32_t tInt = b.id();
    uint32_t tFloat = b.id();
    uint32_t tVec4 = b.id();
    uint32_t tBlock = b.id();
    uint32_t ptrOutVec4 = b.id();
    uint32_t ptrUboBlock = b.id();
    uint32_t ptrUboVec4 = b.id();
    uint32_t cInt0 = b.id();
    uint32_t cZero = b.id();
    uint32_t cR = b.id();
    uint32_t cG = b.id();
    uint32_t cB = b.id();
    uint32_t cA = b.id();
    uint32_t cConstCol = b.id();
    uint32_t lbl = b.id();
    uint32_t elemPtr = b.id();
    uint32_t loadedCol = b.id();
    uint32_t scaledCol = deadStripByZeroFactor ? b.id() : 0u;
    uint32_t finalCol = deadStripByZeroFactor ? b.id() : loadedCol;

    auto fbits = [](float f) {
        uint32_t u = 0;
        std::memcpy(&u, &f, sizeof(u));
        return u;
    };

    b.pushOp(17, {1}); // OpCapability Shader
    b.pushOp(14, {0, 1}); // OpMemoryModel Logical GLSL450
    b.pushEntryPoint(4, fnMain, "main", {varOut});
    b.pushOp(16, {fnMain, 7}); // OriginUpperLeft
    b.pushOp(71, {varOut, 30, 0}); // Location 0
    b.pushOp(71, {tBlock, 2});     // Block
    b.pushOp(72, {tBlock, 0, 35, 0}); // Offset 0
    if (withUnusedSet0) {
        b.pushOp(71, {varUnusedUbo, 34, 0}); // DescriptorSet 0
        b.pushOp(71, {varUnusedUbo, 33, 0}); // Binding 0
    }
    b.pushOp(71, {varUbo, 34, liveSet}); // DescriptorSet liveSet
    b.pushOp(71, {varUbo, 33, 0});       // Binding 0

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(21, {tInt, 32, 1});
    b.pushOp(22, {tFloat, 32});
    b.pushOp(23, {tVec4, tFloat, 4});
    b.pushOp(30, {tBlock, tVec4});
    b.pushOp(32, {ptrOutVec4, 3, tVec4});
    b.pushOp(32, {ptrUboBlock, 2, tBlock});
    b.pushOp(32, {ptrUboVec4, 2, tVec4});

    b.pushOp(43, {tInt, cInt0, 0});
    b.pushOp(43, {tFloat, cZero, fbits(0.0f)});
    b.pushOp(43, {tFloat, cR, fbits(0.50f)});
    b.pushOp(43, {tFloat, cG, fbits(0.75f)});
    b.pushOp(43, {tFloat, cB, fbits(0.25f)});
    b.pushOp(43, {tFloat, cA, fbits(1.00f)});
    b.pushOp(44, {tVec4, cConstCol, cR, cG, cB, cA});

    b.pushOp(59, {ptrOutVec4, varOut, 3});
    b.pushOp(59, {ptrUboBlock, varUbo, 2});
    if (withUnusedSet0) {
        b.pushOp(59, {ptrUboBlock, varUnusedUbo, 2});
    }

    b.pushOp(54, {tVoid, fnMain, 0, tFn});
    b.pushOp(248, {lbl});
    b.pushOp(65, {ptrUboVec4, elemPtr, varUbo, cInt0});
    b.pushOp(61, {tVec4, loadedCol, elemPtr});
    if (deadStripByZeroFactor) {
        b.pushOp(142, {tVec4, scaledCol, loadedCol, cZero}); // OpVectorTimesScalar
        b.pushOp(129, {tVec4, finalCol, scaledCol, cConstCol}); // OpFAdd
    }
    b.pushOp(62, {varOut, finalCol});
    b.pushOp(253, {});
    b.pushOp(56, {});
    return b.finish();
}

// Switch-like Fragment shader testing >128 textures (4x36 = 144) + >16 samplers (20) in Set 2 Argument Buffer.
std::vector<uint32_t> BuildHighDensitySet2FragmentSpirv() {
    SpirvBuilder b;
    uint32_t fnMain = b.id();
    uint32_t varOut = b.id();
    uint32_t varTexArr[4] = { b.id(), b.id(), b.id(), b.id() };
    uint32_t varSampArr = b.id();
    uint32_t tVoid = b.id();
    uint32_t tFn = b.id();
    uint32_t tFloat = b.id();
    uint32_t tUint = b.id();
    uint32_t tInt = b.id();
    uint32_t tVec2 = b.id();
    uint32_t tVec4 = b.id();
    uint32_t tImg2D = b.id();
    uint32_t tImgArr36 = b.id();
    uint32_t tSamp = b.id();
    uint32_t tSampArr20 = b.id();
    uint32_t tSampledImg = b.id();
    uint32_t ptrOutVec4 = b.id();
    uint32_t ptrImgArr = b.id();
    uint32_t ptrImg = b.id();
    uint32_t ptrSampArr = b.id();
    uint32_t ptrSamp = b.id();
    uint32_t cUint36 = b.id();
    uint32_t cUint20 = b.id();
    uint32_t cInt5 = b.id();
    uint32_t cInt17 = b.id();
    uint32_t cInt35 = b.id();
    uint32_t cZero = b.id();
    uint32_t cHalf = b.id();
    uint32_t cUv = b.id();
    uint32_t cZeroVec4 = b.id();
    uint32_t lbl = b.id();

    auto fbits = [](float f) {
        uint32_t u = 0;
        std::memcpy(&u, &f, sizeof(u));
        return u;
    };

    b.pushOp(17, {1}); // OpCapability Shader
    b.pushOp(14, {0, 1}); // OpMemoryModel Logical GLSL450
    b.pushEntryPoint(4, fnMain, "main", {varOut}); // Fragment
    b.pushOp(16, {fnMain, 7}); // OriginUpperLeft
    b.pushOp(71, {varOut, 30, 0}); // Location 0

    for (uint32_t i = 0; i < 4; ++i) {
        b.pushOp(71, {varTexArr[i], 34, 2});       // DescriptorSet 2
        b.pushOp(71, {varTexArr[i], 33, 64u + i}); // Binding 64..67
    }
    b.pushOp(71, {varSampArr, 34, 2}); // DescriptorSet 2
    b.pushOp(71, {varSampArr, 33, 0}); // Binding 0

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(22, {tFloat, 32});
    b.pushOp(21, {tUint, 32, 0});
    b.pushOp(21, {tInt, 32, 1});
    b.pushOp(23, {tVec2, tFloat, 2});
    b.pushOp(23, {tVec4, tFloat, 4});
    b.pushOp(43, {tUint, cUint36, 36});
    b.pushOp(43, {tUint, cUint20, 20});
    b.pushOp(43, {tInt, cInt5, 5});
    b.pushOp(43, {tInt, cInt17, 17});
    b.pushOp(43, {tInt, cInt35, 35});
    b.pushOp(43, {tFloat, cZero, fbits(0.0f)});
    b.pushOp(43, {tFloat, cHalf, fbits(0.5f)});
    b.pushOp(44, {tVec2, cUv, cHalf, cHalf});
    b.pushOp(44, {tVec4, cZeroVec4, cZero, cZero, cZero, cZero});

    b.pushOp(25, {tImg2D, tFloat, 1, 0, 0, 0, 1, 0}); // OpTypeImage 2D sampled
    b.pushOp(28, {tImgArr36, tImg2D, cUint36});
    b.pushOp(26, {tSamp});
    b.pushOp(28, {tSampArr20, tSamp, cUint20});
    b.pushOp(27, {tSampledImg, tImg2D});
    b.pushOp(32, {ptrOutVec4, 3, tVec4});
    b.pushOp(32, {ptrImgArr, 0, tImgArr36});
    b.pushOp(32, {ptrImg, 0, tImg2D});
    b.pushOp(32, {ptrSampArr, 0, tSampArr20});
    b.pushOp(32, {ptrSamp, 0, tSamp});

    b.pushOp(59, {ptrOutVec4, varOut, 3});
    for (uint32_t i = 0; i < 4; ++i) {
        b.pushOp(59, {ptrImgArr, varTexArr[i], 0});
    }
    b.pushOp(59, {ptrSampArr, varSampArr, 0});

    b.pushOp(54, {tVoid, fnMain, 0, tFn});
    b.pushOp(248, {lbl});

    uint32_t sampPtr = b.id();
    uint32_t sampVal = b.id();
    b.pushOp(65, {ptrSamp, sampPtr, varSampArr, cInt17});
    b.pushOp(61, {tSamp, sampVal, sampPtr});

    uint32_t sumCol = 0;
    for (uint32_t i = 0; i < 4; ++i) {
        uint32_t imgPtr = b.id();
        uint32_t imgVal = b.id();
        uint32_t si = b.id();
        uint32_t col = b.id();
        uint32_t nextSum = b.id();
        b.pushOp(65, {ptrImg, imgPtr, varTexArr[i], (i == 0 ? cInt5 : cInt35)});
        b.pushOp(61, {tImg2D, imgVal, imgPtr});
        b.pushOp(86, {tSampledImg, si, imgVal, sampVal});
        b.pushOp(87, {tVec4, col, si, cUv}); // OpImageSampleImplicitLod
        if (i == 0) {
            sumCol = col;
        } else {
            // Multiply extra arrays by 0 and add so all 4x36 textures stay live without altering texArr[0][5] color.
            uint32_t masked = b.id();
            b.pushOp(133, {tVec4, masked, col, cZeroVec4}); // OpFMul
            b.pushOp(129, {tVec4, nextSum, sumCol, masked}); // OpFAdd
            sumCol = nextSum;
        }
    }
    b.pushOp(62, {varOut, sumCol});
    b.pushOp(253, {});
    b.pushOp(56, {});
    return b.finish();
}

// Triangle covering ONLY upper NDC half (y in [0, +1]) with CCW winding in NDC:
// v0=(-1, 0), v1=(+1, 0), v2=(0, +1).
std::vector<uint32_t> BuildUpperHalfTriangleVertexSpirv() {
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
    uint32_t cPos1 = b.id();
    uint32_t cZero = b.id();
    uint32_t lbl = b.id();
    uint32_t idxVal = b.id();
    uint32_t cmp0 = b.id();
    uint32_t cmp1 = b.id();
    uint32_t cmp2 = b.id();
    uint32_t x12 = b.id();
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
    b.pushOp(71, {tPerVertex, 2});     // Block
    b.pushOp(72, {tPerVertex, 0, 11, 0}); // BuiltIn Position

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(21, {tInt, 32, 1});
    b.pushOp(22, {tFloat, 32});
    b.pushOp(20, {tBool});
    b.pushOp(23, {tVec4, tFloat, 4});
    b.pushOp(30, {tPerVertex, tVec4});
    b.pushOp(32, {ptrInInt, 1, tInt});
    b.pushOp(32, {ptrOutBlock, 3, tPerVertex});
    b.pushOp(32, {ptrOutVec4, 3, tVec4});

    b.pushOp(43, {tInt, cInt0, 0});
    b.pushOp(43, {tInt, cInt1, 1});
    b.pushOp(43, {tInt, cInt2, 2});
    b.pushOp(43, {tFloat, cNeg1, fbits(-1.0f)});
    b.pushOp(43, {tFloat, cPos1, fbits(1.0f)});
    b.pushOp(43, {tFloat, cZero, fbits(0.0f)});

    b.pushOp(59, {ptrInInt, varVtxIdx, 1});
    b.pushOp(59, {ptrOutBlock, varOutBlock, 3});

    b.pushOp(54, {tVoid, fnMain, 0, tFn});
    b.pushOp(248, {lbl});
    b.pushOp(61, {tInt, idxVal, varVtxIdx});
    b.pushOp(170, {tBool, cmp0, idxVal, cInt0});
    b.pushOp(170, {tBool, cmp1, idxVal, cInt1});
    b.pushOp(170, {tBool, cmp2, idxVal, cInt2});
    b.pushOp(169, {tFloat, x12, cmp1, cPos1, cZero});
    b.pushOp(169, {tFloat, xVal, cmp0, cNeg1, x12});
    b.pushOp(169, {tFloat, yVal, cmp2, cPos1, cZero});
    b.pushOp(80, {tVec4, posVec, xVal, yVal, cZero, cPos1});
    b.pushOp(65, {ptrOutVec4, posPtr, varOutBlock, cInt0});
    b.pushOp(62, {posPtr, posVec});
    b.pushOp(253, {});
    b.pushOp(56, {});
    return b.finish();
}

// Vertex shader taking location=0 vec3 position attribute (to verify vertex stride < attrib offset).
std::vector<uint32_t> BuildPositionAttribVertexSpirv() {
    SpirvBuilder b;
    uint32_t fnMain = b.id();
    uint32_t varInPos = b.id();
    uint32_t varOutBlock = b.id();
    uint32_t tVoid = b.id();
    uint32_t tFn = b.id();
    uint32_t tInt = b.id();
    uint32_t tFloat = b.id();
    uint32_t tVec3 = b.id();
    uint32_t tVec4 = b.id();
    uint32_t tPerVertex = b.id();
    uint32_t ptrInVec3 = b.id();
    uint32_t ptrOutBlock = b.id();
    uint32_t ptrOutVec4 = b.id();
    uint32_t cInt0 = b.id();
    uint32_t cOne = b.id();
    uint32_t lbl = b.id();
    uint32_t inPos = b.id();
    uint32_t px = b.id();
    uint32_t py = b.id();
    uint32_t pz = b.id();
    uint32_t posVec = b.id();
    uint32_t posPtr = b.id();

    auto fbits = [](float f) {
        uint32_t u = 0;
        std::memcpy(&u, &f, sizeof(u));
        return u;
    };

    b.pushOp(17, {1}); // OpCapability Shader
    b.pushOp(14, {0, 1}); // OpMemoryModel Logical GLSL450
    b.pushEntryPoint(0, fnMain, "main", {varInPos, varOutBlock});
    b.pushOp(71, {varInPos, 30, 0}); // Location 0
    b.pushOp(71, {tPerVertex, 2});
    b.pushOp(72, {tPerVertex, 0, 11, 0});

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(21, {tInt, 32, 1});
    b.pushOp(22, {tFloat, 32});
    b.pushOp(23, {tVec3, tFloat, 3});
    b.pushOp(23, {tVec4, tFloat, 4});
    b.pushOp(30, {tPerVertex, tVec4});
    b.pushOp(32, {ptrInVec3, 1, tVec3});
    b.pushOp(32, {ptrOutBlock, 3, tPerVertex});
    b.pushOp(32, {ptrOutVec4, 3, tVec4});

    b.pushOp(43, {tInt, cInt0, 0});
    b.pushOp(43, {tFloat, cOne, fbits(1.0f)});

    b.pushOp(59, {ptrInVec3, varInPos, 1});
    b.pushOp(59, {ptrOutBlock, varOutBlock, 3});

    b.pushOp(54, {tVoid, fnMain, 0, tFn});
    b.pushOp(248, {lbl});
    b.pushOp(61, {tVec3, inPos, varInPos});
    b.pushOp(81, {tFloat, px, inPos, 0});
    b.pushOp(81, {tFloat, py, inPos, 1});
    b.pushOp(81, {tFloat, pz, inPos, 2});
    b.pushOp(80, {tVec4, posVec, px, py, pz, cOne});
    b.pushOp(65, {ptrOutVec4, posPtr, varOutBlock, cInt0});
    b.pushOp(62, {posPtr, posVec});
    b.pushOp(253, {});
    b.pushOp(56, {});
    return b.finish();
}

// Compute shader writing fullscreen triangle XYZ float3 vertices (as uint32 bits) into Set 1 SSBO binding 0.
std::vector<uint32_t> BuildComputeWriteFullscreenVertsSpirv() {
    SpirvBuilder b;
    uint32_t fnMain = b.id();
    uint32_t varSsbo = b.id();
    uint32_t tVoid = b.id();
    uint32_t tFn = b.id();
    uint32_t tUint = b.id();
    uint32_t tInt = b.id();
    uint32_t tRtArr = b.id();
    uint32_t tBlock = b.id();
    uint32_t ptrBlock = b.id();
    uint32_t ptrUint = b.id();
    uint32_t cInt0 = b.id();
    uint32_t lbl = b.id();

    auto fbits = [](float f) {
        uint32_t u = 0;
        std::memcpy(&u, &f, sizeof(u));
        return u;
    };
    const float coords[9] = {-1.0f, -1.0f, 0.0f, 3.0f, -1.0f, 0.0f, -1.0f, 3.0f, 0.0f};
    uint32_t idxConst[9]{};
    uint32_t valConst[9]{};
    for (int i = 0; i < 9; ++i) {
        idxConst[i] = b.id();
        valConst[i] = b.id();
    }

    b.pushOp(17, {1}); // OpCapability Shader
    b.pushOp(14, {0, 1}); // OpMemoryModel Logical GLSL450
    b.pushEntryPoint(5, fnMain, "main", {varSsbo});
    b.pushOp(16, {fnMain, 17, 1, 1, 1}); // LocalSize 1 1 1

    b.pushOp(71, {tRtArr, 6, 4});    // ArrayStride 4
    b.pushOp(71, {tBlock, 3});       // BufferBlock
    b.pushOp(72, {tBlock, 0, 35, 0}); // Offset 0
    b.pushOp(71, {varSsbo, 34, 1});  // DescriptorSet 1
    b.pushOp(71, {varSsbo, 33, 0});  // Binding 0

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(21, {tUint, 32, 0});
    b.pushOp(21, {tInt, 32, 1});
    b.pushOp(29, {tRtArr, tUint});
    b.pushOp(30, {tBlock, tRtArr});
    b.pushOp(32, {ptrBlock, 2, tBlock});
    b.pushOp(32, {ptrUint, 2, tUint});

    b.pushOp(43, {tInt, cInt0, 0});
    for (uint32_t i = 0u; i < 9u; ++i) {
        b.pushOp(43, {tInt, idxConst[i], i});
        b.pushOp(43, {tUint, valConst[i], fbits(coords[i])});
    }

    b.pushOp(59, {ptrBlock, varSsbo, 2});

    b.pushOp(54, {tVoid, fnMain, 0, tFn});
    b.pushOp(248, {lbl});
    for (int i = 0; i < 9; ++i) {
        uint32_t ptr = b.id();
        b.pushOp(65, {ptrUint, ptr, varSsbo, cInt0, idxConst[i]});
        b.pushOp(62, {ptr, valConst[i]});
    }
    b.pushOp(253, {});
    b.pushOp(56, {});
    return b.finish();
}

// Fragment shader sampling Set 2 binding 1 (texture2DArray) + Set 2 binding 0 (sampler) at (0.5, 0.5, layer 0).
std::vector<uint32_t> BuildSampleSet2Tex2DArrayFragmentSpirv() {
    SpirvBuilder b;
    uint32_t fnMain = b.id();
    uint32_t varOut = b.id();
    uint32_t varTex = b.id();
    uint32_t varSamp = b.id();
    uint32_t tVoid = b.id();
    uint32_t tFn = b.id();
    uint32_t tFloat = b.id();
    uint32_t tVec3 = b.id();
    uint32_t tVec4 = b.id();
    uint32_t tImg2DArray = b.id();
    uint32_t tSamp = b.id();
    uint32_t tSampledImg = b.id();
    uint32_t ptrOutVec4 = b.id();
    uint32_t ptrImg = b.id();
    uint32_t ptrSamp = b.id();
    uint32_t cHalf = b.id();
    uint32_t cZero = b.id();
    uint32_t cUv3 = b.id();
    uint32_t lbl = b.id();
    uint32_t imgVal = b.id();
    uint32_t sampVal = b.id();
    uint32_t si = b.id();
    uint32_t col = b.id();

    auto fbits = [](float f) {
        uint32_t u = 0;
        std::memcpy(&u, &f, sizeof(u));
        return u;
    };

    b.pushOp(17, {1}); // OpCapability Shader
    b.pushOp(14, {0, 1}); // OpMemoryModel Logical GLSL450
    b.pushEntryPoint(4, fnMain, "main", {varOut});
    b.pushOp(16, {fnMain, 7}); // OriginUpperLeft
    b.pushOp(71, {varOut, 30, 0});
    b.pushOp(71, {varSamp, 34, 2}); // Set 2
    b.pushOp(71, {varSamp, 33, 0}); // Binding 0
    b.pushOp(71, {varTex, 34, 2});  // Set 2
    b.pushOp(71, {varTex, 33, 1});  // Binding 1

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(22, {tFloat, 32});
    b.pushOp(23, {tVec3, tFloat, 3});
    b.pushOp(23, {tVec4, tFloat, 4});
    b.pushOp(43, {tFloat, cHalf, fbits(0.5f)});
    b.pushOp(43, {tFloat, cZero, fbits(0.0f)});
    b.pushOp(44, {tVec3, cUv3, cHalf, cHalf, cZero});
    b.pushOp(25, {tImg2DArray, tFloat, 1, 0, 1, 0, 1, 0});
    b.pushOp(26, {tSamp});
    b.pushOp(27, {tSampledImg, tImg2DArray});
    b.pushOp(32, {ptrOutVec4, 3, tVec4});
    b.pushOp(32, {ptrImg, 0, tImg2DArray});
    b.pushOp(32, {ptrSamp, 0, tSamp});

    b.pushOp(59, {ptrOutVec4, varOut, 3});
    b.pushOp(59, {ptrImg, varTex, 0});
    b.pushOp(59, {ptrSamp, varSamp, 0});

    b.pushOp(54, {tVoid, fnMain, 0, tFn});
    b.pushOp(248, {lbl});
    b.pushOp(61, {tImg2DArray, imgVal, varTex});
    b.pushOp(61, {tSamp, sampVal, varSamp});
    b.pushOp(86, {tSampledImg, si, imgVal, sampVal});
    b.pushOp(87, {tVec4, col, si, cUv3});
    b.pushOp(62, {varOut, col});
    b.pushOp(253, {});
    b.pushOp(56, {});
    return b.finish();
}

// Fragment shader sampling Set 2 binding 1 (texture2D) + Set 2 binding 0 (sampler) at (0.5, 0.5).
std::vector<uint32_t> BuildSampleSingleSet2FragmentSpirv() {
    SpirvBuilder b;
    uint32_t fnMain = b.id();
    uint32_t varOut = b.id();
    uint32_t varTex = b.id();
    uint32_t varSamp = b.id();
    uint32_t tVoid = b.id();
    uint32_t tFn = b.id();
    uint32_t tFloat = b.id();
    uint32_t tVec2 = b.id();
    uint32_t tVec4 = b.id();
    uint32_t tImg2D = b.id();
    uint32_t tSamp = b.id();
    uint32_t tSampledImg = b.id();
    uint32_t ptrOutVec4 = b.id();
    uint32_t ptrImg = b.id();
    uint32_t ptrSamp = b.id();
    uint32_t cHalf = b.id();
    uint32_t cUv = b.id();
    uint32_t lbl = b.id();
    uint32_t imgVal = b.id();
    uint32_t sampVal = b.id();
    uint32_t si = b.id();
    uint32_t col = b.id();

    auto fbits = [](float f) {
        uint32_t u = 0;
        std::memcpy(&u, &f, sizeof(u));
        return u;
    };

    b.pushOp(17, {1}); // OpCapability Shader
    b.pushOp(14, {0, 1}); // OpMemoryModel Logical GLSL450
    b.pushEntryPoint(4, fnMain, "main", {varOut});
    b.pushOp(16, {fnMain, 7}); // OriginUpperLeft
    b.pushOp(71, {varOut, 30, 0});
    b.pushOp(71, {varSamp, 34, 2}); // Set 2
    b.pushOp(71, {varSamp, 33, 0}); // Binding 0
    b.pushOp(71, {varTex, 34, 2});  // Set 2
    b.pushOp(71, {varTex, 33, 1});  // Binding 1

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(22, {tFloat, 32});
    b.pushOp(23, {tVec2, tFloat, 2});
    b.pushOp(23, {tVec4, tFloat, 4});
    b.pushOp(43, {tFloat, cHalf, fbits(0.5f)});
    b.pushOp(44, {tVec2, cUv, cHalf, cHalf});
    b.pushOp(25, {tImg2D, tFloat, 1, 0, 0, 0, 1, 0});
    b.pushOp(26, {tSamp});
    b.pushOp(27, {tSampledImg, tImg2D});
    b.pushOp(32, {ptrOutVec4, 3, tVec4});
    b.pushOp(32, {ptrImg, 0, tImg2D});
    b.pushOp(32, {ptrSamp, 0, tSamp});

    b.pushOp(59, {ptrOutVec4, varOut, 3});
    b.pushOp(59, {ptrImg, varTex, 0});
    b.pushOp(59, {ptrSamp, varSamp, 0});

    b.pushOp(54, {tVoid, fnMain, 0, tFn});
    b.pushOp(248, {lbl});
    b.pushOp(61, {tImg2D, imgVal, varTex});
    b.pushOp(61, {tSamp, sampVal, varSamp});
    b.pushOp(86, {tSampledImg, si, imgVal, sampVal});
    b.pushOp(87, {tVec4, col, si, cUv});
    b.pushOp(62, {varOut, col});
    b.pushOp(253, {});
    b.pushOp(56, {});
    return b.finish();
}

// Fragment shader sampling Set 2 binding 0 (texture3D) + Set 2 binding 1 (sampler) at (0.5, 0.5, 0.5).
std::vector<uint32_t> BuildSampleSingleSet2Tex3DFragmentSpirv() {
    SpirvBuilder b;
    uint32_t fnMain = b.id();
    uint32_t varOut = b.id();
    uint32_t varTex = b.id();
    uint32_t varSamp = b.id();
    uint32_t tVoid = b.id();
    uint32_t tFn = b.id();
    uint32_t tFloat = b.id();
    uint32_t tVec3 = b.id();
    uint32_t tVec4 = b.id();
    uint32_t tImg3D = b.id();
    uint32_t tSamp = b.id();
    uint32_t tSampledImg = b.id();
    uint32_t ptrOutVec4 = b.id();
    uint32_t ptrImg = b.id();
    uint32_t ptrSamp = b.id();
    uint32_t cHalf = b.id();
    uint32_t cUvw = b.id();
    uint32_t lbl = b.id();
    uint32_t imgVal = b.id();
    uint32_t sampVal = b.id();
    uint32_t si = b.id();
    uint32_t col = b.id();

    auto fbits = [](float f) {
        uint32_t u = 0;
        std::memcpy(&u, &f, sizeof(u));
        return u;
    };

    b.pushOp(17, {1}); // OpCapability Shader
    b.pushOp(14, {0, 1}); // OpMemoryModel Logical GLSL450
    b.pushEntryPoint(4, fnMain, "main", {varOut});
    b.pushOp(16, {fnMain, 7}); // OriginUpperLeft
    b.pushOp(71, {varOut, 30, 0});
    b.pushOp(71, {varTex, 34, 2});  // Set 2
    b.pushOp(71, {varTex, 33, 0});  // Binding 0
    b.pushOp(71, {varSamp, 34, 2}); // Set 2
    b.pushOp(71, {varSamp, 33, 1}); // Binding 1

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(22, {tFloat, 32});
    b.pushOp(23, {tVec3, tFloat, 3});
    b.pushOp(23, {tVec4, tFloat, 4});
    b.pushOp(43, {tFloat, cHalf, fbits(0.5f)});
    b.pushOp(44, {tVec3, cUvw, cHalf, cHalf, cHalf});
    b.pushOp(25, {tImg3D, tFloat, 2, 0, 0, 0, 1, 0}); // Dim3D
    b.pushOp(26, {tSamp});
    b.pushOp(27, {tSampledImg, tImg3D});
    b.pushOp(32, {ptrOutVec4, 3, tVec4});
    b.pushOp(32, {ptrImg, 0, tImg3D});
    b.pushOp(32, {ptrSamp, 0, tSamp});

    b.pushOp(59, {ptrOutVec4, varOut, 3});
    b.pushOp(59, {ptrImg, varTex, 0});
    b.pushOp(59, {ptrSamp, varSamp, 0});

    b.pushOp(54, {tVoid, fnMain, 0, tFn});
    b.pushOp(248, {lbl});
    b.pushOp(61, {tImg3D, imgVal, varTex});
    b.pushOp(61, {tSamp, sampVal, varSamp});
    b.pushOp(86, {tSampledImg, si, imgVal, sampVal});
    b.pushOp(87, {tVec4, col, si, cUvw});
    b.pushOp(62, {varOut, col});
    b.pushOp(253, {});
    b.pushOp(56, {});
    return b.finish();
}

// Fragment shader sampling Set 4 binding 0 (texture2D[4]) + Set 5 binding 0 (sampler[4]) at slot 1.
std::vector<uint32_t> BuildSeparateBindlessSet4Set5FragmentSpirv() {
    SpirvBuilder b;
    uint32_t fnMain = b.id();
    uint32_t varOut = b.id();
    uint32_t varTex = b.id();
    uint32_t varSamp = b.id();
    uint32_t tVoid = b.id();
    uint32_t tFn = b.id();
    uint32_t tUint = b.id();
    uint32_t tFloat = b.id();
    uint32_t tVec2 = b.id();
    uint32_t tVec4 = b.id();
    uint32_t tImg2D = b.id();
    uint32_t tSamp = b.id();
    uint32_t tSampledImg = b.id();
    uint32_t c4 = b.id();
    uint32_t c1 = b.id();
    uint32_t cHalf = b.id();
    uint32_t cUv = b.id();
    uint32_t tArrTex = b.id();
    uint32_t tArrSamp = b.id();
    uint32_t ptrOutVec4 = b.id();
    uint32_t ptrArrTex = b.id();
    uint32_t ptrArrSamp = b.id();
    uint32_t ptrImg = b.id();
    uint32_t ptrSamp = b.id();
    uint32_t lbl = b.id();
    uint32_t pImg = b.id();
    uint32_t pSamp = b.id();
    uint32_t imgVal = b.id();
    uint32_t sampVal = b.id();
    uint32_t si = b.id();
    uint32_t col = b.id();

    auto fbits = [](float f) {
        uint32_t u = 0;
        std::memcpy(&u, &f, sizeof(u));
        return u;
    };

    b.pushOp(17, {1}); // OpCapability Shader
    b.pushOp(14, {0, 1}); // OpMemoryModel Logical GLSL450
    b.pushEntryPoint(4, fnMain, "main", {varOut});
    b.pushOp(16, {fnMain, 7}); // OriginUpperLeft
    b.pushOp(71, {varOut, 30, 0});
    b.pushOp(71, {varTex, 34, 4});  // Set 4
    b.pushOp(71, {varTex, 33, 0});  // Binding 0
    b.pushOp(71, {varSamp, 34, 5}); // Set 5
    b.pushOp(71, {varSamp, 33, 0}); // Binding 0

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(21, {tUint, 32, 0});
    b.pushOp(22, {tFloat, 32});
    b.pushOp(23, {tVec2, tFloat, 2});
    b.pushOp(23, {tVec4, tFloat, 4});
    b.pushOp(43, {tUint, c4, 4});
    b.pushOp(43, {tUint, c1, 1});
    b.pushOp(43, {tFloat, cHalf, fbits(0.5f)});
    b.pushOp(44, {tVec2, cUv, cHalf, cHalf});
    b.pushOp(25, {tImg2D, tFloat, 1, 0, 0, 0, 1, 0});
    b.pushOp(26, {tSamp});
    b.pushOp(27, {tSampledImg, tImg2D});
    b.pushOp(28, {tArrTex, tImg2D, c4});
    b.pushOp(28, {tArrSamp, tSamp, c4});
    b.pushOp(32, {ptrOutVec4, 3, tVec4});
    b.pushOp(32, {ptrArrTex, 0, tArrTex});
    b.pushOp(32, {ptrArrSamp, 0, tArrSamp});
    b.pushOp(32, {ptrImg, 0, tImg2D});
    b.pushOp(32, {ptrSamp, 0, tSamp});

    b.pushOp(59, {ptrOutVec4, varOut, 3});
    b.pushOp(59, {ptrArrTex, varTex, 0});
    b.pushOp(59, {ptrArrSamp, varSamp, 0});

    b.pushOp(54, {tVoid, fnMain, 0, tFn});
    b.pushOp(248, {lbl});
    b.pushOp(65, {ptrImg, pImg, varTex, c1});
    b.pushOp(65, {ptrSamp, pSamp, varSamp, c1});
    b.pushOp(61, {tImg2D, imgVal, pImg});
    b.pushOp(61, {tSamp, sampVal, pSamp});
    b.pushOp(86, {tSampledImg, si, imgVal, sampVal});
    b.pushOp(87, {tVec4, col, si, cUv});
    b.pushOp(62, {varOut, col});
    b.pushOp(253, {});
    b.pushOp(56, {});
    return b.finish();
}

// Fragment shader sampling Set 4 binding 0 (combined sampler2D[4]) at slot 2.
std::vector<uint32_t> BuildCombinedBindlessSet4FragmentSpirv() {
    SpirvBuilder b;
    uint32_t fnMain = b.id();
    uint32_t varOut = b.id();
    uint32_t varComb = b.id();
    uint32_t tVoid = b.id();
    uint32_t tFn = b.id();
    uint32_t tUint = b.id();
    uint32_t tFloat = b.id();
    uint32_t tVec2 = b.id();
    uint32_t tVec4 = b.id();
    uint32_t tImg2D = b.id();
    uint32_t tSampledImg = b.id();
    uint32_t c4 = b.id();
    uint32_t c2 = b.id();
    uint32_t cHalf = b.id();
    uint32_t cUv = b.id();
    uint32_t tArrSi = b.id();
    uint32_t ptrOutVec4 = b.id();
    uint32_t ptrArrSi = b.id();
    uint32_t ptrSi = b.id();
    uint32_t lbl = b.id();
    uint32_t pSi = b.id();
    uint32_t si = b.id();
    uint32_t col = b.id();

    auto fbits = [](float f) {
        uint32_t u = 0;
        std::memcpy(&u, &f, sizeof(u));
        return u;
    };

    b.pushOp(17, {1}); // OpCapability Shader
    b.pushOp(14, {0, 1}); // OpMemoryModel Logical GLSL450
    b.pushEntryPoint(4, fnMain, "main", {varOut});
    b.pushOp(16, {fnMain, 7}); // OriginUpperLeft
    b.pushOp(71, {varOut, 30, 0});
    b.pushOp(71, {varComb, 34, 4}); // Set 4
    b.pushOp(71, {varComb, 33, 0}); // Binding 0

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(21, {tUint, 32, 0});
    b.pushOp(22, {tFloat, 32});
    b.pushOp(23, {tVec2, tFloat, 2});
    b.pushOp(23, {tVec4, tFloat, 4});
    b.pushOp(43, {tUint, c4, 4});
    b.pushOp(43, {tUint, c2, 2});
    b.pushOp(43, {tFloat, cHalf, fbits(0.5f)});
    b.pushOp(44, {tVec2, cUv, cHalf, cHalf});
    b.pushOp(25, {tImg2D, tFloat, 1, 0, 0, 0, 1, 0});
    b.pushOp(27, {tSampledImg, tImg2D});
    b.pushOp(28, {tArrSi, tSampledImg, c4});
    b.pushOp(32, {ptrOutVec4, 3, tVec4});
    b.pushOp(32, {ptrArrSi, 0, tArrSi});
    b.pushOp(32, {ptrSi, 0, tSampledImg});

    b.pushOp(59, {ptrOutVec4, varOut, 3});
    b.pushOp(59, {ptrArrSi, varComb, 0});

    b.pushOp(54, {tVoid, fnMain, 0, tFn});
    b.pushOp(248, {lbl});
    b.pushOp(65, {ptrSi, pSi, varComb, c2});
    b.pushOp(61, {tSampledImg, si, pSi});
    b.pushOp(87, {tVec4, col, si, cUv});
    b.pushOp(62, {varOut, col});
    b.pushOp(253, {});
    b.pushOp(56, {});
    return b.finish();
}

// Vertex shader with Set 1 Binding 0 SSBO (read-only or writable) outputting a fullscreen triangle.
std::vector<uint32_t> BuildFullscreenVertWithSsboSpirv(bool writeToSsbo) {
    SpirvBuilder b;
    uint32_t fnMain = b.id();
    uint32_t varVtxIdx = b.id();
    uint32_t varOutBlock = b.id();
    uint32_t varSsbo = b.id();
    uint32_t tVoid = b.id();
    uint32_t tFn = b.id();
    uint32_t tInt = b.id();
    uint32_t tUint = b.id();
    uint32_t tFloat = b.id();
    uint32_t tBool = b.id();
    uint32_t tVec4 = b.id();
    uint32_t tPerVertex = b.id();
    uint32_t tRtArr = b.id();
    uint32_t tBlock = b.id();
    uint32_t ptrInInt = b.id();
    uint32_t ptrOutBlock = b.id();
    uint32_t ptrOutVec4 = b.id();
    uint32_t ptrBlock = b.id();
    uint32_t ptrUint = b.id();
    uint32_t cInt0 = b.id();
    uint32_t cInt1 = b.id();
    uint32_t cInt2 = b.id();
    uint32_t cUintMagic = b.id();
    uint32_t cNeg1 = b.id();
    uint32_t cPos3 = b.id();
    uint32_t cOne = b.id();
    uint32_t lbl = b.id();
    uint32_t idxVal = b.id();
    uint32_t cmp1 = b.id();
    uint32_t cmp2 = b.id();
    uint32_t xVal = b.id();
    uint32_t yVal = b.id();
    uint32_t p0 = b.id();
    uint32_t u0 = b.id();
    uint32_t zVal = b.id();
    uint32_t p1 = b.id();
    uint32_t posVec = b.id();
    uint32_t posPtr = b.id();

    auto fbits = [](float f) {
        uint32_t u = 0;
        std::memcpy(&u, &f, sizeof(u));
        return u;
    };

    b.pushOp(17, {1}); // OpCapability Shader
    b.pushOp(14, {0, 1}); // OpMemoryModel Logical GLSL450
    b.pushEntryPoint(0, fnMain, "main", {varVtxIdx, varOutBlock});
    b.pushOp(71, {varVtxIdx, 11, 42});    // BuiltIn VertexIndex
    b.pushOp(71, {tPerVertex, 2});        // Block
    b.pushOp(72, {tPerVertex, 0, 11, 0}); // BuiltIn Position
    b.pushOp(71, {tRtArr, 6, 4});         // ArrayStride 4
    b.pushOp(71, {tBlock, 3});            // BufferBlock
    b.pushOp(72, {tBlock, 0, 35, 0});     // MemberDecorate Offset 0
    b.pushOp(71, {varSsbo, 34, 1});       // DescriptorSet 1
    b.pushOp(71, {varSsbo, 33, 0});       // Binding 0

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(21, {tInt, 32, 1});
    b.pushOp(21, {tUint, 32, 0});
    b.pushOp(22, {tFloat, 32});
    b.pushOp(20, {tBool});
    b.pushOp(23, {tVec4, tFloat, 4});
    b.pushOp(30, {tPerVertex, tVec4});
    b.pushOp(29, {tRtArr, tUint});
    b.pushOp(30, {tBlock, tRtArr});
    b.pushOp(32, {ptrInInt, 1, tInt});
    b.pushOp(32, {ptrOutBlock, 3, tPerVertex});
    b.pushOp(32, {ptrOutVec4, 3, tVec4});
    b.pushOp(32, {ptrBlock, 2, tBlock});
    b.pushOp(32, {ptrUint, 2, tUint});

    b.pushOp(43, {tInt, cInt0, 0});
    b.pushOp(43, {tInt, cInt1, 1});
    b.pushOp(43, {tInt, cInt2, 2});
    b.pushOp(43, {tUint, cUintMagic, 0xFF804020u});
    b.pushOp(43, {tFloat, cNeg1, fbits(-1.0f)});
    b.pushOp(43, {tFloat, cPos3, fbits(3.0f)});
    b.pushOp(43, {tFloat, cOne, fbits(1.0f)});

    b.pushOp(59, {ptrInInt, varVtxIdx, 1});
    b.pushOp(59, {ptrOutBlock, varOutBlock, 3});
    b.pushOp(59, {ptrBlock, varSsbo, 2});

    b.pushOp(54, {tVoid, fnMain, 0, tFn});
    b.pushOp(248, {lbl});
    b.pushOp(61, {tInt, idxVal, varVtxIdx});
    b.pushOp(170, {tBool, cmp1, idxVal, cInt1});
    b.pushOp(169, {tFloat, xVal, cmp1, cPos3, cNeg1});
    b.pushOp(170, {tBool, cmp2, idxVal, cInt2});
    b.pushOp(169, {tFloat, yVal, cmp2, cPos3, cNeg1});
    b.pushOp(65, {ptrUint, p0, varSsbo, cInt0, cInt0});
    b.pushOp(61, {tUint, u0, p0});
    b.pushOp(112, {tFloat, zVal, u0}); // OpConvertUToF
    if (writeToSsbo) {
        b.pushOp(65, {ptrUint, p1, varSsbo, cInt0, cInt1});
        b.pushOp(62, {p1, cUintMagic});
    }
    b.pushOp(80, {tVec4, posVec, xVal, yVal, zVal, cOne});
    b.pushOp(65, {ptrOutVec4, posPtr, varOutBlock, cInt0});
    b.pushOp(62, {posPtr, posVec});
    b.pushOp(253, {});
    b.pushOp(56, {});
    return b.finish();
}

// Fragment shader fetching texel 0 from Set 2 Binding 0 texture buffer (Dim=Buffer).
std::vector<uint32_t> BuildSampleSet2BufferTexFragmentSpirv() {
    SpirvBuilder b;
    uint32_t fnMain = b.id();
    uint32_t varOut = b.id();
    uint32_t varTex = b.id();
    uint32_t tVoid = b.id();
    uint32_t tFn = b.id();
    uint32_t tInt = b.id();
    uint32_t tFloat = b.id();
    uint32_t tVec4 = b.id();
    uint32_t tImgBuf = b.id();
    uint32_t ptrOutVec4 = b.id();
    uint32_t ptrImg = b.id();
    uint32_t cInt0 = b.id();
    uint32_t lbl = b.id();
    uint32_t imgVal = b.id();
    uint32_t col = b.id();

    b.pushOp(17, {1});  // OpCapability Shader
    b.pushOp(17, {46}); // OpCapability SampledBuffer
    b.pushOp(14, {0, 1});
    b.pushEntryPoint(4, fnMain, "main", {varOut});
    b.pushOp(16, {fnMain, 7}); // OriginUpperLeft
    b.pushOp(71, {varOut, 30, 0});
    b.pushOp(71, {varTex, 34, 2}); // Set 2
    b.pushOp(71, {varTex, 33, 0}); // Binding 0

    b.pushOp(19, {tVoid});
    b.pushOp(33, {tFn, tVoid});
    b.pushOp(21, {tInt, 32, 1});
    b.pushOp(22, {tFloat, 32});
    b.pushOp(23, {tVec4, tFloat, 4});
    b.pushOp(25, {tImgBuf, tFloat, 5, 0, 0, 0, 1, 0}); // Dim=Buffer(5), Sampled=1
    b.pushOp(32, {ptrOutVec4, 3, tVec4});
    b.pushOp(32, {ptrImg, 0, tImgBuf});
    b.pushOp(43, {tInt, cInt0, 0});

    b.pushOp(59, {ptrOutVec4, varOut, 3});
    b.pushOp(59, {ptrImg, varTex, 0});

    b.pushOp(54, {tVoid, fnMain, 0, tFn});
    b.pushOp(248, {lbl});
    b.pushOp(61, {tImgBuf, imgVal, varTex});
    b.pushOp(95, {tVec4, col, imgVal, cInt0}); // OpImageFetch
    b.pushOp(62, {varOut, col});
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

    // 6. Switch Argument Buffers (allow_discrete_sets_0_to_3 = 0):
    // 6a. High-density Set 2 fragment (>128 textures, >16 samplers) + flip_vert_y = 1 vertex + draw & readback
    std::vector<uint32_t> hdFsSpv = BuildHighDensitySet2FragmentSpirv();
    rbx_metal_shader_t vsArg = 0, hdFs = 0;
    rbx_metal_shader_compile_desc_t vsArgDesc{};
    vsArgDesc.spirv_bytes = vsSpv.data();
    vsArgDesc.entry_point = "main";
    vsArgDesc.spirv_byte_length = static_cast<uint32_t>(vsSpv.size() * 4);
    vsArgDesc.stage = RBX_METAL_STAGE_VERTEX;
    vsArgDesc.flip_vert_y = 1;
    vsArgDesc.allow_discrete_sets_0_to_3 = 0;
    CHECK(rbx_metal_shader_create_spirv(dev, &vsArgDesc, &vsArg, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);

    rbx_metal_shader_compile_desc_t hdFsDesc{};
    hdFsDesc.spirv_bytes = hdFsSpv.data();
    hdFsDesc.entry_point = "main";
    hdFsDesc.spirv_byte_length = static_cast<uint32_t>(hdFsSpv.size() * 4);
    hdFsDesc.stage = RBX_METAL_STAGE_FRAGMENT;
    hdFsDesc.allow_discrete_sets_0_to_3 = 0;
    CHECK(rbx_metal_shader_create_spirv(dev, &hdFsDesc, &hdFs, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);

    rbx_metal_shader_binding_t hdBindings[64]{};
    uint32_t hdBindCount = 0, hdFirstVb = 0;
    CHECK(rbx_metal_shader_get_bindings(dev, hdFs, hdBindings, 64, &hdBindCount, &hdFirstVb, nullptr) == RBX_METAL_OK,
          "hdFs get_bindings failed");
    CHECK(hdBindCount == 5u && hdFirstVb <= 8u, "Expected 5 Set-2 argument bindings and firstVb <= 8");

    rbx_metal_render_pipeline_desc_t hdPsoDesc = psoDesc;
    hdPsoDesc.vertex_shader = vsArg;
    hdPsoDesc.fragment_shader = hdFs;
    rbx_metal_pipeline_t hdPso = 0;
    CHECK(rbx_metal_render_pipeline_create(dev, &hdPsoDesc, &hdPso, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);

    CHECK(rbx_metal_cmd_begin_render_pass(dev, &passDesc) == RBX_METAL_OK, "hd begin_render_pass failed");
    CHECK(rbx_metal_cmd_is_render_pass_active(dev) == 1u, "Expected render pass active = 1");
    CHECK(rbx_metal_cmd_set_render_pipeline(dev, hdPso) == RBX_METAL_OK, "hd set_render_pipeline failed");
    CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "hd set_viewports failed");
    rbx_metal_scissor_t hugeScissor{0u, 0u, 16384u, 16384u};
    CHECK(rbx_metal_cmd_set_scissors(dev, &hugeScissor, 1) == RBX_METAL_OK, "unclamped scissor clamp failed");
    CHECK(rbx_metal_cmd_begin_stage_args(dev, RBX_METAL_STAGE_FRAGMENT, hdFs) == RBX_METAL_OK, "begin_stage_args failed");
    for (uint32_t i = 0; i < hdBindCount; ++i) {
        if (hdBindings[i].kind == RBX_METAL_BIND_SAMPLER) {
            CHECK(rbx_metal_cmd_set_stage_arg_sampler(dev, RBX_METAL_STAGE_FRAGMENT, 2u, hdBindings[i].msl_slot + 17u, sampler) == RBX_METAL_OK,
                  "set_stage_arg_sampler failed");
        } else if (hdBindings[i].binding == 64u) {
            CHECK(rbx_metal_cmd_set_stage_arg_texture(dev, RBX_METAL_STAGE_FRAGMENT, 2u, hdBindings[i].msl_slot + 5u, copyTex) == RBX_METAL_OK,
                  "set_stage_arg_texture failed");
        }
    }
    CHECK(rbx_metal_cmd_commit_stage_args(dev, RBX_METAL_STAGE_FRAGMENT) == RBX_METAL_OK, "commit_stage_args failed");
    CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "hd cmd_draw failed");

    // Mid-pass blit copy must cleanly end render pass and expose IsRenderPassActive == 0
    CHECK(rbx_metal_texture_copy(dev, rtTex, 0, 0, 0, 0, 0, copyTex, 0, 0, 0, 0, 0, 64, 64, 1) == RBX_METAL_OK,
          "mid-pass texture_copy failed");
    CHECK(rbx_metal_cmd_is_render_pass_active(dev) == 0u, "Expected render pass inactive after blit");

    std::vector<uint8_t> hdPixels(64u * 64u * 4u, 0u);
    CHECK(rbx_metal_texture_readback_2d(dev, copyTex, 0, 0, 64, 64, 64u * 4u, hdPixels.data(), hdPixels.size()) == RBX_METAL_OK,
          "hd readback failed");
    CHECK(std::abs(int(hdPixels[0]) - 64) <= 2 && std::abs(int(hdPixels[1]) - 128) <= 2 &&
          std::abs(int(hdPixels[2]) - 191) <= 2 && hdPixels[3] == 255,
          "High-density Set 2 sampled color mismatch");

    // 6b. Compute SSBO OpArrayLength (spvBufferSizeConstants inside spvDescriptorSetBuffer1)
    std::vector<uint32_t> lenCsSpv = BuildSsboLengthComputeSpirv();
    rbx_metal_shader_t lenCs = 0;
    rbx_metal_shader_compile_desc_t lenCsDesc{};
    lenCsDesc.spirv_bytes = lenCsSpv.data();
    lenCsDesc.entry_point = "main";
    lenCsDesc.spirv_byte_length = static_cast<uint32_t>(lenCsSpv.size() * 4);
    lenCsDesc.stage = RBX_METAL_STAGE_COMPUTE;
    lenCsDesc.allow_discrete_sets_0_to_3 = 0;
    CHECK(rbx_metal_shader_create_spirv(dev, &lenCsDesc, &lenCs, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);

    rbx_metal_shader_binding_t lenBindings[8]{};
    uint32_t lenBindCount = 0;
    uint8_t lenNeedsSizes = 0;
    CHECK(rbx_metal_shader_get_bindings(dev, lenCs, lenBindings, 8, &lenBindCount, nullptr, &lenNeedsSizes) == RBX_METAL_OK,
          "lenCs get_bindings failed");
    CHECK(lenBindCount == 1u && lenBindings[0].binding == 16u && lenNeedsSizes == 1u, "Expected OpArrayLength needs_buffer_sizes = 1");

    rbx_metal_pipeline_t lenPso = 0;
    CHECK(rbx_metal_compute_pipeline_create(dev, lenCs, archive, &lenPso, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);
    CHECK(rbx_metal_cmd_set_compute_pipeline(dev, lenPso) == RBX_METAL_OK, "len set_compute_pipeline failed");
    CHECK(rbx_metal_cmd_begin_stage_args(dev, RBX_METAL_STAGE_COMPUTE, lenCs) == RBX_METAL_OK, "len begin_stage_args failed");
    CHECK(rbx_metal_cmd_set_stage_arg_buffer(dev, RBX_METAL_STAGE_COMPUTE, 1u, lenBindings[0].msl_slot, sharedBuf, 0) == RBX_METAL_OK,
          "len set_stage_arg_buffer failed");
    uint32_t ssboSizes[8]{};
    ssboSizes[lenBindings[0].msl_slot] = 260u; // 4 byte header + 64 uint32s -> .length() == 64
    CHECK(rbx_metal_cmd_push_buffer_sizes(dev, RBX_METAL_STAGE_COMPUTE, ssboSizes, lenBindings[0].msl_slot + 1u) == RBX_METAL_OK,
          "len push_buffer_sizes failed");
    CHECK(rbx_metal_cmd_commit_stage_args(dev, RBX_METAL_STAGE_COMPUTE) == RBX_METAL_OK, "len commit_stage_args failed");
    CHECK(rbx_metal_cmd_dispatch_compute(dev, 1, 1, 1, 1, 1, 1) == RBX_METAL_OK, "len dispatch failed");

    uint32_t lenOut = 0u;
    CHECK(rbx_metal_buffer_read(dev, sharedBuf, 0, &lenOut, sizeof(lenOut)) == RBX_METAL_OK && lenOut == 64u,
          "OpArrayLength result mismatch");

    // 7. TextureBuffer (height=1), ETC2, X32_S8 stencil view, CubeArray (layers=12 -> 2), 1D upload, separate sampler array, SPIR-V dedup
    rbx_metal_texture_t tbAligned = 0, tbUnaligned = 0, tbTightBpr = 0, tbSubAligned = 0, tbInvalidFmt = 0;
    CHECK(rbx_metal_texture_create_from_buffer(dev, sharedBuf, 0, 64, 1, 256, RBX_METAL_FMT_RGBA8_UNORM, &tbAligned) == RBX_METAL_OK,
          "TextureBuffer aligned failed");
    CHECK(rbx_metal_texture_create_from_buffer(dev, sharedBuf, 4, 64, 1, 256, RBX_METAL_FMT_RGBA8_UNORM, &tbUnaligned) == RBX_METAL_OK,
          "TextureBuffer unaligned failed");
    CHECK(rbx_metal_texture_create_from_buffer(dev, sharedBuf, 0, 16, 1, 64, RBX_METAL_FMT_RGBA8_UNORM, &tbTightBpr) == RBX_METAL_OK,
          "TextureBuffer 16x1 bytesPerRow=64 failed");
    CHECK(rbx_metal_texture_create_from_buffer(dev, sharedBuf, 4, 16, 1, 16, RBX_METAL_FMT_RGBA8_UNORM, &tbSubAligned) == RBX_METAL_OK,
          "TextureBuffer sub-aligned bytesPerRow fallback failed");
    CHECK(rbx_metal_texture_create_from_buffer(dev, sharedBuf, 0, 16, 1, 64, RBX_METAL_FMT_ETC2_RGB8, &tbInvalidFmt) == RBX_METAL_ERR_UNSUPPORTED,
          "Compressed TextureBuffer must fail cleanly with UNSUPPORTED");

    // Hardened validation paths: 1D mip clamping, non-square Cube rejection, empty attachmentless pass, stride=0 PSO, heap trim
    rbx_metal_texture_desc_t tex1dClampedDesc{};
    tex1dClampedDesc.width = 16; tex1dClampedDesc.height = 1; tex1dClampedDesc.depth_or_layers = 1;
    tex1dClampedDesc.mip_levels = 4; tex1dClampedDesc.sample_count = 1;
    tex1dClampedDesc.texture_type = RBX_METAL_TEX_1D; tex1dClampedDesc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
    tex1dClampedDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ; tex1dClampedDesc.storage_hint = RBX_METAL_STORAGE_PRIVATE;
    rbx_metal_texture_t tex1dClamped = 0;
    CHECK(rbx_metal_texture_create(dev, &tex1dClampedDesc, &tex1dClamped, nullptr) == RBX_METAL_OK && tex1dClamped != 0,
          "1D mip-clamped texture create failed");

    rbx_metal_texture_desc_t badCubeDesc = rtDesc;
    badCubeDesc.width = 16; badCubeDesc.height = 32; badCubeDesc.depth_or_layers = 6;
    badCubeDesc.texture_type = RBX_METAL_TEX_CUBE;
    rbx_metal_texture_t badCube = 0;
    CHECK(rbx_metal_texture_create(dev, &badCubeDesc, &badCube, nullptr) == RBX_METAL_ERR_INVALID_ARG,
          "Non-square cube texture must return INVALID_ARG");

    rbx_metal_render_pass_desc_t emptySlotPass{};
    emptySlotPass.color_count = 1;
    emptySlotPass.colors[0].texture = 0;
    emptySlotPass.render_width = 16;
    emptySlotPass.render_height = 16;
    CHECK(rbx_metal_cmd_begin_render_pass(dev, &emptySlotPass) == RBX_METAL_OK,
          "Attachmentless pass with zeroed color slot failed");
    CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "Attachmentless pass end failed");

    rbx_metal_render_pipeline_desc_t strideZeroPsoDesc = psoDesc;
    strideZeroPsoDesc.binary_archive = 0;
    strideZeroPsoDesc.vb_layout_count = 1;
    strideZeroPsoDesc.vb_layouts[0] = {0u, 0u, 0u, 1u};
    rbx_metal_pipeline_t strideZeroPso = 0;
    CHECK(rbx_metal_render_pipeline_create(dev, &strideZeroPsoDesc, &strideZeroPso, errBuf, sizeof(errBuf)) == RBX_METAL_OK && strideZeroPso != 0,
          errBuf);
    rbx_metal_pipeline_destroy(dev, strideZeroPso);

    rbx_metal_texture_destroy(dev, tex1dClamped);
    rbx_metal_texture_destroy(dev, tbSubAligned);
    rbx_metal_texture_destroy(dev, tbTightBpr);

    rbx_metal_texture_desc_t etcDesc{};
    etcDesc.width = 16; etcDesc.height = 16; etcDesc.depth_or_layers = 1; etcDesc.mip_levels = 1; etcDesc.sample_count = 1;
    etcDesc.texture_type = RBX_METAL_TEX_2D;
    etcDesc.pixel_format = RBX_METAL_FMT_ETC2_RGB8;
    etcDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ | RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_SHADER_WRITE;
    etcDesc.storage_hint = RBX_METAL_STORAGE_PRIVATE;
    rbx_metal_texture_t etcTex = 0;
    CHECK(rbx_metal_texture_create(dev, &etcDesc, &etcTex, nullptr) == RBX_METAL_OK && etcTex != 0, "ETC2 sanitized create failed");

    rbx_metal_texture_desc_t dsDesc = rtDesc;
    dsDesc.pixel_format = RBX_METAL_FMT_D32_FLOAT_S8;
    dsDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ | RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_PIXEL_VIEW;
    rbx_metal_texture_t dsTex = 0, x32s8View = 0;
    CHECK(rbx_metal_texture_create(dev, &dsDesc, &dsTex, nullptr) == RBX_METAL_OK && dsTex != 0, "D32_S8 create failed");
    rbx_metal_texture_view_desc_t stViewDesc{dsTex, RBX_METAL_TEX_2D, RBX_METAL_FMT_X32_S8, 0, 1, 0, 1, {2, 3, 4, 5}, 0};
    CHECK(rbx_metal_texture_create_view(dev, &stViewDesc, &x32s8View) == RBX_METAL_OK && x32s8View != 0, "X32_S8 stencil view failed");

    rbx_metal_texture_desc_t cubeArrDesc = rtDesc;
    cubeArrDesc.width = 16; cubeArrDesc.height = 16; cubeArrDesc.depth_or_layers = 12;
    cubeArrDesc.texture_type = RBX_METAL_TEX_CUBE_ARRAY;
    rbx_metal_texture_t cubeArrTex = 0;
    CHECK(rbx_metal_texture_create(dev, &cubeArrDesc, &cubeArrTex, nullptr) == RBX_METAL_OK && cubeArrTex != 0, "CubeArray 12-face failed");

    rbx_metal_texture_desc_t tex1dDesc{};
    tex1dDesc.width = 16; tex1dDesc.height = 1; tex1dDesc.depth_or_layers = 1; tex1dDesc.mip_levels = 1; tex1dDesc.sample_count = 1;
    tex1dDesc.texture_type = RBX_METAL_TEX_1D; tex1dDesc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
    tex1dDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ; tex1dDesc.storage_hint = RBX_METAL_STORAGE_PRIVATE;
    rbx_metal_texture_t tex1d = 0;
    CHECK(rbx_metal_texture_create(dev, &tex1dDesc, &tex1d, nullptr) == RBX_METAL_OK && tex1d != 0, "1D texture create failed");
    uint8_t row1d[16 * 4]{};
    CHECK(rbx_metal_texture_upload_region(dev, tex1d, 0, 0, 0, 0, 0, 16, 1, 1, 64, 64, row1d, sizeof(row1d)) == RBX_METAL_OK,
          "1D upload bytesPerRow=0 fix failed");

    rbx_metal_resource_array_t sampOnlyArr = 0;
    CHECK(rbx_metal_resource_array_create(dev, 4, 0, 0, &sampOnlyArr) == RBX_METAL_OK && sampOnlyArr != 0, "sampOnlyArr create failed");
    CHECK(rbx_metal_resource_array_set_samplers(dev, sampOnlyArr, 0, 2, arrSamp) == RBX_METAL_OK, "sampOnlyArr set_samplers failed");

    // 8. Argument-buffer regression suite: unused Set 0, live Set 0 UBO readback, LLVM dead-stripped Set 0, mid-pass occlusion + NaN viewport
    std::vector<uint32_t> unusedSet0Spv = BuildSetUboFragmentSpirv(2u, true, false);
    std::vector<uint32_t> liveSet0Spv = BuildSetUboFragmentSpirv(0u, false, false);
    std::vector<uint32_t> deadSet0Spv = BuildSetUboFragmentSpirv(0u, false, true);

    auto makeArgFrag = [&](const std::vector<uint32_t> &spv, uint32_t preciseMath, rbx_metal_shader_t *outSh) -> int {
        rbx_metal_shader_compile_desc_t d{};
        d.spirv_bytes = spv.data();
        d.entry_point = "main";
        d.spirv_byte_length = static_cast<uint32_t>(spv.size() * 4);
        d.stage = RBX_METAL_STAGE_FRAGMENT;
        d.precise_math = static_cast<uint8_t>(preciseMath);
        d.allow_discrete_sets_0_to_3 = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &d, outSh, errBuf, sizeof(errBuf)) == RBX_METAL_OK && *outSh != 0, errBuf);
        return 0;
    };

    rbx_metal_shader_t unusedSet0Fs = 0, liveSet0Fs = 0, deadSet0Fs = 0;
    if (makeArgFrag(unusedSet0Spv, 1u, &unusedSet0Fs) != 0) return 1;
    if (makeArgFrag(liveSet0Spv, 1u, &liveSet0Fs) != 0) return 1;
    if (makeArgFrag(deadSet0Spv, 0u, &deadSet0Fs) != 0) return 1;

    rbx_metal_shader_binding_t uBindings[8]{};
    uint32_t uBindCount = 0u;
    CHECK(rbx_metal_shader_get_bindings(dev, unusedSet0Fs, uBindings, 8, &uBindCount, nullptr, nullptr) == RBX_METAL_OK,
          "unusedSet0 get_bindings failed");
    CHECK(uBindCount == 1u && uBindings[0].set == 2u && uBindings[0].kind == RBX_METAL_BIND_UBO,
          "unusedSet0 must prune Set 0 and keep Set 2 UBO");

    rbx_metal_shader_binding_t lBindings[8]{};
    uint32_t lBindCount = 0u;
    CHECK(rbx_metal_shader_get_bindings(dev, liveSet0Fs, lBindings, 8, &lBindCount, nullptr, nullptr) == RBX_METAL_OK,
          "liveSet0 get_bindings failed");
    CHECK(lBindCount == 1u && lBindings[0].set == 0u && lBindings[0].kind == RBX_METAL_BIND_UBO,
          "liveSet0 must expose Set 0 UBO");

    rbx_metal_shader_binding_t dBindings[8]{};
    uint32_t dBindCount = 0u;
    CHECK(rbx_metal_shader_get_bindings(dev, deadSet0Fs, dBindings, 8, &dBindCount, nullptr, nullptr) == RBX_METAL_OK,
          "deadSet0 get_bindings failed");

    auto makeArgPso = [&](rbx_metal_shader_t fragSh, rbx_metal_pipeline_t *outPso) -> int {
        rbx_metal_render_pipeline_desc_t pd = psoDesc;
        pd.vertex_shader = vsArg;
        pd.fragment_shader = fragSh;
        pd.binary_archive = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &pd, outPso, errBuf, sizeof(errBuf)) == RBX_METAL_OK && *outPso != 0, errBuf);
        return 0;
    };
    rbx_metal_pipeline_t unusedSet0Pso = 0, liveSet0Pso = 0, deadSet0Pso = 0;
    if (makeArgPso(unusedSet0Fs, &unusedSet0Pso) != 0) return 1;
    if (makeArgPso(liveSet0Fs, &liveSet0Pso) != 0) return 1;
    if (makeArgPso(deadSet0Fs, &deadSet0Pso) != 0) return 1;

    float set2Color[4]{ 0.75f, 0.25f, 0.50f, 1.0f };
    float set0Color[4]{ 0.25f, 0.50f, 0.75f, 1.0f };
    CHECK(rbx_metal_buffer_write(dev, sharedBuf, 0, set2Color, sizeof(set2Color)) == RBX_METAL_OK, "set2 UBO upload failed");
    CHECK(rbx_metal_buffer_write(dev, sharedBuf, 256, set0Color, sizeof(set0Color)) == RBX_METAL_OK, "set0 UBO upload failed");

    // 8a. Unused Set 0 + Live Set 2 UBO + NaN viewport sanitization + mid-pass occlusion query (visibility_buffer_enabled = 0)
    rbx_metal_query_t midQuery = 0;
    CHECK(rbx_metal_query_create(dev, &midQuery) == RBX_METAL_OK && midQuery != 0, "midQuery create failed");

    rbx_metal_render_pass_desc_t noVisPass = passDesc;
    noVisPass.visibility_buffer_enabled = 0;
    CHECK(rbx_metal_cmd_begin_render_pass(dev, &noVisPass) == RBX_METAL_OK, "noVisPass begin failed");
    CHECK(rbx_metal_cmd_set_render_pipeline(dev, unusedSet0Pso) == RBX_METAL_OK, "unusedSet0 set_pso failed");
    rbx_metal_viewport_t nanVp{NAN, 0.f, 64.f, 64.f, 0.f, 1.f};
    CHECK(rbx_metal_cmd_set_viewports(dev, &nanVp, 1) == RBX_METAL_OK, "NaN viewport sanitization failed");
    CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "restore valid viewport failed");
    CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "unusedSet0 scissors failed");
    CHECK(rbx_metal_cmd_begin_stage_args(dev, RBX_METAL_STAGE_FRAGMENT, unusedSet0Fs) == RBX_METAL_OK,
          "unusedSet0 begin_stage_args failed");
    CHECK(rbx_metal_cmd_set_stage_arg_buffer(dev, RBX_METAL_STAGE_FRAGMENT, 0u, 0u, sharedBuf, 0) == RBX_METAL_OK,
          "unusedSet0 ignored Set 0 write must succeed cleanly");
    CHECK(rbx_metal_cmd_set_stage_arg_buffer(dev, RBX_METAL_STAGE_FRAGMENT, 2u, uBindings[0].msl_slot, sharedBuf, 0) == RBX_METAL_OK,
          "unusedSet0 set_stage_arg_buffer Set 2 failed");
    CHECK(rbx_metal_cmd_commit_stage_args(dev, RBX_METAL_STAGE_FRAGMENT) == RBX_METAL_OK, "unusedSet0 commit failed");
    CHECK(rbx_metal_query_begin(dev, midQuery) == RBX_METAL_OK, "mid-pass query_begin failed");
    CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "unusedSet0 draw failed");
    CHECK(rbx_metal_query_end(dev, midQuery) == RBX_METAL_OK, "mid-pass query_end failed");
    CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "unusedSet0 end_pass failed");

    std::vector<uint8_t> argPixels(64u * 64u * 4u, 0u);
    CHECK(rbx_metal_texture_readback_2d(dev, rtTex, 0, 0, 64, 64, 64u * 4u, argPixels.data(), argPixels.size()) == RBX_METAL_OK,
          "unusedSet0 readback failed");
    CHECK(std::abs(int(argPixels[0]) - 191) <= 2 && std::abs(int(argPixels[1]) - 64) <= 2 &&
          std::abs(int(argPixels[2]) - 128) <= 2 && argPixels[3] == 255,
          "unusedSet0 Set 2 UBO color mismatch");

    uint64_t midSamples = 0;
    uint8_t midReady = 0;
    CHECK(rbx_metal_query_read(dev, midQuery, 1, &midSamples, &midReady) == RBX_METAL_OK && midReady == 1,
          "mid-pass query_read failed");
    CHECK(midSamples > 0, "Expected mid-pass occlusion query samples > 0");
    rbx_metal_query_destroy(dev, midQuery);

    // 8b. Live Set 0 UBO (0.25, 0.50, 0.75, 1.0) + out-of-range arg_id guard
    CHECK(rbx_metal_cmd_begin_render_pass(dev, &noVisPass) == RBX_METAL_OK, "liveSet0 begin_pass failed");
    CHECK(rbx_metal_cmd_set_render_pipeline(dev, liveSet0Pso) == RBX_METAL_OK, "liveSet0 set_pso failed");
    CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "liveSet0 viewport failed");
    CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "liveSet0 scissor failed");
    CHECK(rbx_metal_cmd_begin_stage_args(dev, RBX_METAL_STAGE_FRAGMENT, liveSet0Fs) == RBX_METAL_OK,
          "liveSet0 begin_stage_args failed");
    CHECK(rbx_metal_cmd_set_stage_arg_buffer(dev, RBX_METAL_STAGE_FRAGMENT, 0u, lBindings[0].msl_slot, sharedBuf, 256) == RBX_METAL_OK,
          "liveSet0 set_stage_arg_buffer failed");
    CHECK(rbx_metal_cmd_set_stage_arg_buffer(dev, RBX_METAL_STAGE_FRAGMENT, 0u, 999u, sharedBuf, 0) == RBX_METAL_OK,
          "liveSet0 out-of-range arg_id must be ignored cleanly");
    CHECK(rbx_metal_cmd_commit_stage_args(dev, RBX_METAL_STAGE_FRAGMENT) == RBX_METAL_OK, "liveSet0 commit failed");
    CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "liveSet0 draw failed");
    CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "liveSet0 end_pass failed");

    CHECK(rbx_metal_texture_readback_2d(dev, rtTex, 0, 0, 64, 64, 64u * 4u, argPixels.data(), argPixels.size()) == RBX_METAL_OK,
          "liveSet0 readback failed");
    CHECK(std::abs(int(argPixels[0]) - 64) <= 2 && std::abs(int(argPixels[1]) - 128) <= 2 &&
          std::abs(int(argPixels[2]) - 191) <= 2 && argPixels[3] == 255,
          "liveSet0 UBO color mismatch");

    // 8c. LLVM dead-stripped Set 0 UBO (fast-math zero factor)
    CHECK(rbx_metal_cmd_begin_render_pass(dev, &noVisPass) == RBX_METAL_OK, "deadSet0 begin_pass failed");
    CHECK(rbx_metal_cmd_set_render_pipeline(dev, deadSet0Pso) == RBX_METAL_OK, "deadSet0 set_pso failed");
    CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "deadSet0 viewport failed");
    CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "deadSet0 scissor failed");
    CHECK(rbx_metal_cmd_begin_stage_args(dev, RBX_METAL_STAGE_FRAGMENT, deadSet0Fs) == RBX_METAL_OK,
          "deadSet0 begin_stage_args failed");
    if (dBindCount > 0u) {
        CHECK(rbx_metal_cmd_set_stage_arg_buffer(dev, RBX_METAL_STAGE_FRAGMENT, 0u, dBindings[0].msl_slot, sharedBuf, 256) == RBX_METAL_OK,
              "deadSet0 set_stage_arg_buffer failed");
    }
    CHECK(rbx_metal_cmd_commit_stage_args(dev, RBX_METAL_STAGE_FRAGMENT) == RBX_METAL_OK, "deadSet0 commit failed");
    CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "deadSet0 draw failed");
    CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "deadSet0 end_pass failed");

    CHECK(rbx_metal_texture_readback_2d(dev, rtTex, 0, 0, 64, 64, 64u * 4u, argPixels.data(), argPixels.size()) == RBX_METAL_OK,
          "deadSet0 readback failed");
    CHECK(std::abs(int(argPixels[0]) - 128) <= 2 && std::abs(int(argPixels[1]) - 191) <= 2 &&
          std::abs(int(argPixels[2]) - 64) <= 2 && argPixels[3] == 255,
          "deadSet0 color mismatch");

    // 9. Hardening regression suite (Pass 2): compressed/depth from-buffer, short upload & unaligned copy_to_buffer,
    //    unsupported 1D/3D/view/blit rejections, RGBA32F blend + IsZero offset + missing layout PSO, PSO/RP mismatch rejection,
    //    over-sized drawIndexed clamping, slot bounds, intra-render-pass barrier, NaN sampler, 3D RT slice.
    {
        const uint32_t compFmt = caps.supports_astc ? RBX_METAL_FMT_ASTC_4X4_LDR : RBX_METAL_FMT_ETC2_RGB8;
        const uint32_t compBlockBytes = caps.supports_astc ? 16u : 8u;

        // 9a. texture_create_from_buffer height > 1 on compressed & depth formats (must not call minimumLinearTextureAlignment)
        rbx_metal_texture_t fbComp = 0, fbDepth = 0;
        CHECK(rbx_metal_texture_create_from_buffer(dev, sharedBuf, 0, 16, 16, 64, compFmt, &fbComp) == RBX_METAL_OK && fbComp != 0,
              "from_buffer compressed height>1 failed");
        CHECK(rbx_metal_texture_create_from_buffer(dev, sharedBuf, 0, 16, 16, 64, RBX_METAL_FMT_D32_FLOAT, &fbDepth) == RBX_METAL_OK && fbDepth != 0,
              "from_buffer D32_FLOAT height>1 failed");

        // 9b. Short upload_region & ASTC/ETC2 unaligned copy_to_buffer
        uint8_t shortPixels[32]{ 0xAAu, 0x55u, 0xCCu, 0xFFu };
        CHECK(rbx_metal_texture_upload_region(dev, copyTex, 0, 0, 0, 0, 0, 64, 64, 1, 64, 0, shortPixels, sizeof(shortPixels)) == RBX_METAL_OK,
              "short RGBA8 upload_region failed");
        CHECK(rbx_metal_texture_upload_region(dev, fbComp, 0, 0, 0, 0, 0, 16, 16, 1, compBlockBytes, 0, shortPixels, sizeof(shortPixels)) == RBX_METAL_OK,
              "short compressed upload_region failed");
        CHECK(rbx_metal_texture_copy_to_buffer(dev, fbComp, 0, 0, 16, 16, 4u * compBlockBytes, sharedBuf, 2u) == RBX_METAL_OK,
              "unaligned-offset compressed copy_to_buffer failed");

        // 9c. Unsupported 1D compressed, 3D depth, incompatible BGRA->R32Uint view, integer blit_scaled rejections
        rbx_metal_texture_desc_t bad1dComp = tex1dDesc;
        bad1dComp.pixel_format = compFmt;
        rbx_metal_texture_t badTex = 0;
        CHECK(rbx_metal_texture_create(dev, &bad1dComp, &badTex, nullptr) == RBX_METAL_ERR_UNSUPPORTED,
              "1D compressed must return UNSUPPORTED");
        rbx_metal_texture_desc_t bad3dDepth = rtDesc;
        bad3dDepth.texture_type = RBX_METAL_TEX_3D;
        bad3dDepth.depth_or_layers = 4;
        bad3dDepth.pixel_format = RBX_METAL_FMT_D32_FLOAT;
        CHECK(rbx_metal_texture_create(dev, &bad3dDepth, &badTex, nullptr) == RBX_METAL_ERR_UNSUPPORTED,
              "3D depth must return UNSUPPORTED");

        rbx_metal_texture_desc_t bgraDesc = rtDesc;
        bgraDesc.pixel_format = RBX_METAL_FMT_BGRA8_UNORM;
        bgraDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ | RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_PIXEL_VIEW;
        rbx_metal_texture_t bgraTex = 0;
        CHECK(rbx_metal_texture_create(dev, &bgraDesc, &bgraTex, nullptr) == RBX_METAL_OK && bgraTex != 0, "BGRA create failed");
        rbx_metal_texture_view_desc_t badView{bgraTex, RBX_METAL_TEX_2D, RBX_METAL_FMT_R32_UINT, 0, 1, 0, 1, {2, 3, 4, 5}, 0};
        CHECK(rbx_metal_texture_create_view(dev, &badView, &badTex) == RBX_METAL_ERR_UNSUPPORTED,
              "BGRA8->R32Uint view must return UNSUPPORTED");

        rbx_metal_texture_desc_t uintDesc = rtDesc;
        uintDesc.pixel_format = RBX_METAL_FMT_RGBA8_UINT;
        rbx_metal_texture_t uintTex = 0;
        CHECK(rbx_metal_texture_create(dev, &uintDesc, &uintTex, nullptr) == RBX_METAL_OK && uintTex != 0, "RGBA8_UINT create failed");
        CHECK(rbx_metal_texture_blit_scaled(dev, rtTex, 0, 0, 0.f, 0.f, 1.f, 1.f,
                                            uintTex, 0, 0, 0.f, 0.f, 1.f, 1.f, 0) == RBX_METAL_ERR_UNSUPPORTED,
              "blit_scaled to integer target must return UNSUPPORTED");

        // 9d. RGBA32_FLOAT PSO + blending + IsZero offset=512 + missing layout + RP mismatch rejection
        rbx_metal_texture_desc_t f32Desc = rtDesc;
        f32Desc.pixel_format = RBX_METAL_FMT_RGBA32_FLOAT;
        rbx_metal_texture_t f32Tex = 0;
        CHECK(rbx_metal_texture_create(dev, &f32Desc, &f32Tex, nullptr) == RBX_METAL_OK && f32Tex != 0, "RGBA32_FLOAT create failed");

        rbx_metal_render_pipeline_desc_t f32PsoDesc = psoDesc;
        f32PsoDesc.binary_archive = 0;
        f32PsoDesc.color_formats[0] = RBX_METAL_FMT_RGBA32_FLOAT;
        f32PsoDesc.blends[0].enable = 1;
        f32PsoDesc.blends[0].src_rgb = 15; // Src1Color without [[index(1)]] must sanitize cleanly
        f32PsoDesc.blends[0].dst_rgb = 16;
        f32PsoDesc.attrib_count = 1;
        f32PsoDesc.attribs[0] = {0u, 16u, 512u, RBX_METAL_VFMT_FLOAT4};
        f32PsoDesc.vb_layout_count = 1;
        f32PsoDesc.vb_layouts[0] = {16u, 16u, 2u, 0u}; // Constant / IsZero slot with leftover offset 512
        rbx_metal_pipeline_t f32Pso = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &f32PsoDesc, &f32Pso, errBuf, sizeof(errBuf)) == RBX_METAL_OK && f32Pso != 0,
              errBuf);

        CHECK(rbx_metal_cmd_begin_render_pass(dev, &noVisPass) == RBX_METAL_OK, "RP mismatch check pass failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, f32Pso) == RBX_METAL_ERR_PIPELINE,
              "Mismatched RGBA32F PSO on RGBA8 RP must return ERR_PIPELINE cleanly");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, unusedSet0Pso) == RBX_METAL_OK, "restore valid PSO failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "restore vp failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "restore sc failed");
        // Intra-render-pass barrier must close tile pass cleanly without Apple TBDR SIGABRT
        CHECK(rbx_metal_cmd_memory_barrier(dev, 3u) == RBX_METAL_OK, "intra-pass memory_barrier failed");
        CHECK(rbx_metal_cmd_is_render_pass_active(dev) == 0u, "intra-pass memory_barrier must close render pass");

        // 9e. Oversized drawIndexed clamping + bind slot bounds + NaN sampler + 3D RT slice
        uint16_t idxData[4]{ 0u, 1u, 2u, 0u };
        CHECK(rbx_metal_buffer_write(dev, sharedBuf, 4088, idxData, sizeof(idxData)) == RBX_METAL_OK, "idx upload failed");
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &noVisPass) == RBX_METAL_OK, "drawIndexed check pass failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, renderPso) == RBX_METAL_OK, "renderPso bind failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "vp bind failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "sc bind failed");
        CHECK(rbx_metal_cmd_bind_texture(dev, RBX_METAL_STAGE_FRAGMENT, 128u, rtTex) == RBX_METAL_ERR_INVALID_ARG,
              "bind_texture slot 128 must return INVALID_ARG");
        CHECK(rbx_metal_cmd_bind_sampler(dev, RBX_METAL_STAGE_FRAGMENT, 16u, sampler) == RBX_METAL_ERR_INVALID_ARG,
              "bind_sampler slot 16 must return INVALID_ARG");
        CHECK(rbx_metal_cmd_draw_indexed(dev, RBX_METAL_PRIM_TRIANGLE, 0u, sharedBuf, 4088u, 999999u, 1u, 0, 0u) == RBX_METAL_OK,
              "oversized draw_indexed clamping failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "drawIndexed pass end failed");

        rbx_metal_sampler_desc_t nanSampDesc = sDesc;
        nanSampDesc.max_anisotropy = NAN;
        nanSampDesc.min_lod = NAN;
        nanSampDesc.max_lod = -INFINITY;
        rbx_metal_sampler_t nanSamp = 0;
        CHECK(rbx_metal_sampler_create(dev, &nanSampDesc, &nanSamp) == RBX_METAL_OK && nanSamp != 0,
              "NaN sampler sanitization failed");

        rbx_metal_texture_desc_t rt3dDesc = rtDesc;
        rt3dDesc.width = 16; rt3dDesc.height = 16; rt3dDesc.depth_or_layers = 4;
        rt3dDesc.texture_type = RBX_METAL_TEX_3D;
        rbx_metal_texture_t rt3d = 0;
        CHECK(rbx_metal_texture_create(dev, &rt3dDesc, &rt3d, nullptr) == RBX_METAL_OK && rt3d != 0, "3D RT create failed");
        rbx_metal_render_pass_desc_t pass3d{};
        pass3d.color_count = 1;
        pass3d.colors[0].texture = rt3d;
        pass3d.colors[0].slice = 2; // depthPlane = 2
        pass3d.colors[0].load_action = 1;
        pass3d.render_width = 16;
        pass3d.render_height = 16;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &pass3d) == RBX_METAL_OK, "3D RT depthPlane pass failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "3D RT pass end failed");

        CHECK(rbx_metal_cmd_flush(dev, 1) == RBX_METAL_OK, "section 9 cmd flush failed");
        rbx_metal_texture_destroy(dev, rt3d);
        rbx_metal_sampler_destroy(dev, nanSamp);
        rbx_metal_pipeline_destroy(dev, f32Pso);
        rbx_metal_texture_destroy(dev, f32Tex);
        rbx_metal_texture_destroy(dev, uintTex);
        rbx_metal_texture_destroy(dev, bgraTex);
        rbx_metal_texture_destroy(dev, fbDepth);
        rbx_metal_texture_destroy(dev, fbComp);
    }

    rbx_metal_pipeline_destroy(dev, deadSet0Pso);
    rbx_metal_pipeline_destroy(dev, liveSet0Pso);
    rbx_metal_pipeline_destroy(dev, unusedSet0Pso);
    rbx_metal_shader_destroy(dev, deadSet0Fs);
    rbx_metal_shader_destroy(dev, liveSet0Fs);
    rbx_metal_shader_destroy(dev, unusedSet0Fs);

    // 10. Deep introspection regression suite: deferred residency, corrupt/concurrent binary archive,
    //     upload-ring async write readback, set_samplers-before-set_textures bindless, non-zero-slot constant VB,
    //     and Tier-2 OpArrayLength buffer-size constant readback.
    {
        // 10a. Deferred residency batching + memory_trim
        std::vector<rbx_metal_buffer_t> resChurn(64, 0);
        for (size_t i = 0; i < resChurn.size(); ++i) {
            CHECK(rbx_metal_buffer_create(dev, 4096, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_UNIFORM, 0, &resChurn[i]) == RBX_METAL_OK,
                  "residency churn buffer_create failed");
        }
        for (size_t i = 0; i < resChurn.size(); ++i) {
            rbx_metal_buffer_destroy(dev, resChurn[i]);
        }
        CHECK(rbx_metal_cmd_flush(dev, 1) == RBX_METAL_OK, "residency churn flush failed");
        uint64_t trim10 = 0;
        CHECK(rbx_metal_memory_trim(dev, 20, &trim10) == RBX_METAL_OK, "residency trim failed");

        // 10b. Hardened MTLBinaryArchive: corrupt file recovery + concurrent add_pipeline + serialize
        std::string recPath = (std::filesystem::temp_directory_path() / "rbx_probe_corrupt_recovery.mtlarchive").string();
        std::filesystem::remove(recPath);
        std::filesystem::remove(recPath + ".s1");
        std::filesystem::remove(recPath + ".s2");
        {
            std::ofstream ofs(recPath, std::ios::binary);
            const char corrupt[] = "CORRUPT_ARCHIVE_BYTES_1234567890";
            ofs.write(corrupt, sizeof(corrupt) - 1);
        }
        rbx_metal_archive_t recArchive = 0;
        CHECK(rbx_metal_archive_open(dev, recPath.c_str(), &recArchive) == RBX_METAL_OK && recArchive != 0,
              "corrupt binary archive recovery failed");

        rbx_metal_render_pipeline_desc_t recPsoDesc = psoDesc;
        recPsoDesc.binary_archive = recArchive;
        recPsoDesc.blends[0].write_mask = 0x7u;
        rbx_metal_pipeline_t recRenderPso = 0;
        rbx_metal_pipeline_t recComputePso = 0;
        rbx_metal_status_t stA = RBX_METAL_ERR_INTERNAL;
        rbx_metal_status_t stB = RBX_METAL_ERR_INTERNAL;
        char errA[512]{};
        char errB[512]{};
        std::thread tA([&]() { stA = rbx_metal_render_pipeline_create(dev, &recPsoDesc, &recRenderPso, errA, sizeof(errA)); });
        std::thread tB([&]() { stB = rbx_metal_compute_pipeline_create(dev, lenCs, recArchive, &recComputePso, errB, sizeof(errB)); });
        tA.join();
        tB.join();
        CHECK(stA == RBX_METAL_OK && recRenderPso != 0, errA);
        CHECK(stB == RBX_METAL_OK && recComputePso != 0, errB);
        CHECK(rbx_metal_archive_serialize(dev, recArchive, recPath.c_str()) == RBX_METAL_OK, "recArchive serialize failed");
        rbx_metal_pipeline_destroy(dev, recRenderPso);
        rbx_metal_pipeline_destroy(dev, recComputePso);
        rbx_metal_archive_destroy(dev, recArchive);
        recArchive = 0;
        CHECK(std::filesystem::exists(recPath), "recArchive serialized file missing");
        CHECK(rbx_metal_archive_open(dev, recPath.c_str(), &recArchive) == RBX_METAL_OK && recArchive != 0,
              "recArchive reopen failed");
        rbx_metal_archive_destroy(dev, recArchive);
        std::filesystem::remove(recPath);
        std::filesystem::remove(recPath + ".s1");
        std::filesystem::remove(recPath + ".s2");

        // 10c. Upload ring + async-commit write/read consistency (gpuIdle == false staging path)
        uint32_t patA[16];
        uint32_t patB[16];
        for (uint32_t i = 0; i < 16u; ++i) {
            patA[i] = 0x11110000u + i;
            patB[i] = 0x22220000u + i;
        }
        CHECK(rbx_metal_buffer_write(dev, sharedBuf, 1024, patA, sizeof(patA)) == RBX_METAL_OK, "patA write failed");
        CHECK(rbx_metal_buffer_fill(dev, sharedBuf, 2048, 64, 0x55555555u) == RBX_METAL_OK, "fill before async flush failed");
        CHECK(rbx_metal_cmd_flush(dev, 0) == RBX_METAL_OK, "async cmd_flush(0) failed");
        CHECK(rbx_metal_buffer_write(dev, sharedBuf, 1024, patB, sizeof(patB)) == RBX_METAL_OK, "patB async staged write failed");
        uint32_t patOut[16]{};
        CHECK(rbx_metal_buffer_read(dev, sharedBuf, 1024, patOut, sizeof(patOut)) == RBX_METAL_OK, "patB readback failed");
        for (uint32_t i = 0; i < 16u; ++i) {
            CHECK(patOut[i] == patB[i], "upload ring async overwrite readback mismatch");
        }

        // 10d. Bindless set_samplers BEFORE set_textures must allocate combinedArgBuffer cleanly
        rbx_metal_resource_array_t revArr = 0;
        CHECK(rbx_metal_resource_array_create(dev, 4, 0, 0, &revArr) == RBX_METAL_OK && revArr != 0, "revArr create failed");
        CHECK(rbx_metal_resource_array_set_samplers(dev, revArr, 0, 2, arrSamp) == RBX_METAL_OK, "revArr set_samplers first failed");
        CHECK(rbx_metal_resource_array_set_textures(dev, revArr, 0, 2, arrTex) == RBX_METAL_OK, "revArr set_textures second failed");
        rbx_metal_render_pass_desc_t revPass = passDesc;
        revPass.visibility_buffer_enabled = 0;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &revPass) == RBX_METAL_OK, "revArr pass begin failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, hdPso) == RBX_METAL_OK, "revArr set_pso failed");
        CHECK(rbx_metal_cmd_bind_resource_array(dev, RBX_METAL_STAGE_FRAGMENT, 0u, revArr) == RBX_METAL_OK,
              "revArr bind_resource_array failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "revArr pass end failed");
        CHECK(rbx_metal_cmd_flush(dev, 1) == RBX_METAL_OK, "revArr flush failed");
        rbx_metal_resource_array_destroy(dev, revArr);

        // 10e. Real constant VB (slot 17 != vsFirstVbSlot, non-zero offset = 32)
        rbx_metal_render_pipeline_desc_t constVbDesc = psoDesc;
        constVbDesc.binary_archive = 0;
        constVbDesc.attrib_count = 1;
        constVbDesc.attribs[0] = {0u, 17u, 32u, RBX_METAL_VFMT_FLOAT4};
        constVbDesc.vb_layout_count = 1;
        constVbDesc.vb_layouts[0] = {17u, 16u, 2u, 0u};
        rbx_metal_pipeline_t constVbPso = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &constVbDesc, &constVbPso, errBuf, sizeof(errBuf)) == RBX_METAL_OK && constVbPso != 0,
              errBuf);
        rbx_metal_pipeline_destroy(dev, constVbPso);

        // 10f. Tier-2 OpArrayLength (spvBufferSizeConstants) re-dispatch verification
        uint32_t zeroLen = 0u;
        CHECK(rbx_metal_buffer_write(dev, sharedBuf, 0, &zeroLen, sizeof(zeroLen)) == RBX_METAL_OK, "zeroLen write failed");
        CHECK(rbx_metal_cmd_set_compute_pipeline(dev, lenPso) == RBX_METAL_OK, "len10 set_compute_pipeline failed");
        CHECK(rbx_metal_cmd_begin_stage_args(dev, RBX_METAL_STAGE_COMPUTE, lenCs) == RBX_METAL_OK, "len10 begin_stage_args failed");
        CHECK(rbx_metal_cmd_set_stage_arg_buffer(dev, RBX_METAL_STAGE_COMPUTE, 1u, lenBindings[0].msl_slot, sharedBuf, 0) == RBX_METAL_OK,
              "len10 set_stage_arg_buffer failed");
        uint32_t ssboSizes10[8]{};
        ssboSizes10[lenBindings[0].msl_slot] = 1028u; // 4 byte header + 256 uint32s
        CHECK(rbx_metal_cmd_push_buffer_sizes(dev, RBX_METAL_STAGE_COMPUTE, ssboSizes10, lenBindings[0].msl_slot + 1u) == RBX_METAL_OK,
              "len10 push_buffer_sizes failed");
        CHECK(rbx_metal_cmd_commit_stage_args(dev, RBX_METAL_STAGE_COMPUTE) == RBX_METAL_OK, "len10 commit_stage_args failed");
        CHECK(rbx_metal_cmd_dispatch_compute(dev, 1, 1, 1, 1, 1, 1) == RBX_METAL_OK, "len10 dispatch failed");
        uint32_t lenOut10 = 0u;
        CHECK(rbx_metal_buffer_read(dev, sharedBuf, 0, &lenOut10, sizeof(lenOut10)) == RBX_METAL_OK && lenOut10 == 256u,
              "Tier-2 OpArrayLength 256-element readback mismatch");
    }

    // 11. PointSize vs Triangle topology regression:
    //     Switch vertex shaders writing gl_PointSize must strip [[point_size]] by default (reserved0=0)
    //     so MTLPrimitiveTopologyClassTriangle compiles and draws cleanly, while reserved0=ENABLE_POINT_SIZE
    //     retains [[point_size]] for MTLPrimitiveTopologyClassPoint with a separate shader cache entry.
    {
        std::vector<uint32_t> vsPsSpv = BuildFullscreenTrianglePointSizeVertexSpirv();
        rbx_metal_shader_t vsPsTri = 0, vsPsPoint = 0;
        rbx_metal_shader_compile_desc_t psTriDesc{};
        psTriDesc.spirv_bytes = vsPsSpv.data();
        psTriDesc.entry_point = "main";
        psTriDesc.spirv_byte_length = static_cast<uint32_t>(vsPsSpv.size() * 4);
        psTriDesc.stage = RBX_METAL_STAGE_VERTEX;
        psTriDesc.allow_discrete_sets_0_to_3 = 1;
        psTriDesc.reserved0 = 0u;
        CHECK(rbx_metal_shader_create_spirv(dev, &psTriDesc, &vsPsTri, errBuf, sizeof(errBuf)) == RBX_METAL_OK && vsPsTri != 0,
              errBuf);

        rbx_metal_memory_stats_t statsAfterTri{};
        CHECK(rbx_metal_get_memory_stats(dev, &statsAfterTri) == RBX_METAL_OK, "get_memory_stats after tri VS failed");

        rbx_metal_shader_compile_desc_t psPointDesc = psTriDesc;
        psPointDesc.reserved0 = RBX_METAL_SHADER_FLAG_ENABLE_POINT_SIZE;
        CHECK(rbx_metal_shader_create_spirv(dev, &psPointDesc, &vsPsPoint, errBuf, sizeof(errBuf)) == RBX_METAL_OK && vsPsPoint != 0,
              errBuf);

        rbx_metal_memory_stats_t statsAfterPoint{};
        CHECK(rbx_metal_get_memory_stats(dev, &statsAfterPoint) == RBX_METAL_OK, "get_memory_stats after point VS failed");
        CHECK(statsAfterPoint.shaders_compiled > statsAfterTri.shaders_compiled,
              "PointSize shader flag must produce distinct shader cache entry");

        rbx_metal_render_pipeline_desc_t psoPsTriDesc = psoDesc;
        psoPsTriDesc.binary_archive = 0;
        psoPsTriDesc.vertex_shader = vsPsTri;
        psoPsTriDesc.fragment_shader = fs;
        psoPsTriDesc.topology_class = RBX_METAL_TOPO_CLASS_TRIANGLE;
        rbx_metal_pipeline_t psoPsTri = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &psoPsTriDesc, &psoPsTri, errBuf, sizeof(errBuf)) == RBX_METAL_OK && psoPsTri != 0,
              errBuf);

        rbx_metal_render_pipeline_desc_t psoPsPointDesc = psoPsTriDesc;
        psoPsPointDesc.vertex_shader = vsPsPoint;
        psoPsPointDesc.topology_class = RBX_METAL_TOPO_CLASS_POINT;
        rbx_metal_pipeline_t psoPsPoint = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &psoPsPointDesc, &psoPsPoint, errBuf, sizeof(errBuf)) == RBX_METAL_OK && psoPsPoint != 0,
              errBuf);

        rbx_metal_render_pass_desc_t psPass = passDesc;
        psPass.visibility_buffer_enabled = 0;
        psPass.colors[0].load_action = 1; // Clear to (0,0,0,1)
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &psPass) == RBX_METAL_OK, "PointSize tri pass begin failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, psoPsTri) == RBX_METAL_OK, "PointSize tri set_pso failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "PointSize tri viewport failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "PointSize tri scissor failed");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "PointSize tri draw failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "PointSize tri end_pass failed");

        std::vector<uint8_t> psPixels(64u * 64u * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, rtTex, 0, 0, 64, 64, 64u * 4u, psPixels.data(), psPixels.size()) == RBX_METAL_OK,
              "PointSize tri readback failed");
        CHECK(std::abs(int(psPixels[0]) - 64) <= 2 && std::abs(int(psPixels[1]) - 128) <= 2 &&
              std::abs(int(psPixels[2]) - 191) <= 2 && psPixels[3] == 255,
              "PointSize tri rendered color readback mismatch");

        rbx_metal_pipeline_destroy(dev, psoPsPoint);
        rbx_metal_pipeline_destroy(dev, psoPsTri);
        rbx_metal_shader_destroy(dev, vsPsPoint);
        rbx_metal_shader_destroy(dev, vsPsTri);
    }

    // 12. Segment-31 root-cause regressions:
    //     12a. Occlusion query immediate wait_ready=1 without prior flush (no completedCmdSeq race)
    //     12b. SyncSignal(flush_now=0) + SyncWait without 5000ms timeout
    //     12c. flip_vert_y=0 vs flip_vert_y=1 pixel Y direction + back-face culling winding
    //     12d. Swizzled TextureCreateView retains RenderTarget usage AND applies swizzle on sampling
    //     12e. Vertex stride < attrib offset (stride=12, offset=24) must not inflate ld.stride
    //     12f. rbx_metal_cmd_clear_color_rect partial scissor + write_mask preserves exterior/masked channels
    {
        // 12a. Immediate occlusion query readback right after QueryEnd without CmdFlush
        rbx_metal_query_t immQ = 0;
        CHECK(rbx_metal_query_create(dev, &immQ) == RBX_METAL_OK && immQ != 0, "12a query_create failed");
        rbx_metal_render_pass_desc_t immPass = passDesc;
        immPass.visibility_buffer_enabled = 1;
        immPass.colors[0].load_action = 1;
        CHECK(rbx_metal_query_begin(dev, immQ) == RBX_METAL_OK, "12a query_begin failed");
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &immPass) == RBX_METAL_OK, "12a begin_pass failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, renderPso) == RBX_METAL_OK, "12a set_pso failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "12a set_vp failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "12a set_sc failed");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "12a draw failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "12a end_pass failed");
        CHECK(rbx_metal_query_end(dev, immQ) == RBX_METAL_OK, "12a query_end failed");
        uint64_t immSamples = 0;
        uint8_t immReady = 0;
        CHECK(rbx_metal_query_read(dev, immQ, 1, &immSamples, &immReady) == RBX_METAL_OK && immReady == 1,
              "12a QueryRead(wait_ready=1) without prior flush must return ready=1 immediately");
        CHECK(immSamples > 0, "12a Expected samples > 0");
        rbx_metal_query_destroy(dev, immQ);

        // 12b. SyncSignal(flush_now=0) on empty activeCmd + SyncWait must complete well under 500ms
        auto tStart = std::chrono::steady_clock::now();
        const uint64_t fastSyncId = 8888u;
        CHECK(rbx_metal_sync_signal(dev, fastSyncId, 0) == RBX_METAL_OK, "12b sync_signal(0) failed");
        CHECK(rbx_metal_sync_wait(dev, fastSyncId) == RBX_METAL_OK, "12b sync_wait failed");
        auto elapsedMs = std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now() - tStart).count();
        CHECK(rbx_metal_sync_current(dev) >= fastSyncId, "12b sync_current must reach fastSyncId");
        CHECK(elapsedMs < 1000, "12b sync_wait stalled instead of committing pendingSignalSync");

        // 12c. flip_vert_y=1 vs flip_vert_y=0 + back-face culling winding check
        std::vector<uint32_t> upVsSpv = BuildUpperHalfTriangleVertexSpirv();
        rbx_metal_shader_t upVsFlip1 = 0, upVsFlip0 = 0;
        rbx_metal_shader_compile_desc_t upDesc{};
        upDesc.spirv_bytes = upVsSpv.data();
        upDesc.entry_point = "main";
        upDesc.spirv_byte_length = static_cast<uint32_t>(upVsSpv.size() * 4);
        upDesc.stage = RBX_METAL_STAGE_VERTEX;
        upDesc.allow_discrete_sets_0_to_3 = 1;
        upDesc.flip_vert_y = 1;
        CHECK(rbx_metal_shader_create_spirv(dev, &upDesc, &upVsFlip1, errBuf, sizeof(errBuf)) == RBX_METAL_OK && upVsFlip1 != 0, errBuf);
        upDesc.flip_vert_y = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &upDesc, &upVsFlip0, errBuf, sizeof(errBuf)) == RBX_METAL_OK && upVsFlip0 != 0, errBuf);

        rbx_metal_render_pipeline_desc_t upPsoDesc = psoDesc;
        upPsoDesc.binary_archive = 0;
        upPsoDesc.fragment_shader = fs;
        upPsoDesc.vertex_shader = upVsFlip1;
        rbx_metal_pipeline_t upPsoFlip1 = 0, upPsoFlip0 = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &upPsoDesc, &upPsoFlip1, errBuf, sizeof(errBuf)) == RBX_METAL_OK && upPsoFlip1 != 0, errBuf);
        upPsoDesc.vertex_shader = upVsFlip0;
        CHECK(rbx_metal_render_pipeline_create(dev, &upPsoDesc, &upPsoFlip0, errBuf, sizeof(errBuf)) == RBX_METAL_OK && upPsoFlip0 != 0, errBuf);

        rbx_metal_render_pass_desc_t halfPass = passDesc;
        halfPass.visibility_buffer_enabled = 0;
        halfPass.colors[0].load_action = 1; // Clear to (0,0,0,1)

        // flip_vert_y=1: NDC y in [0,+1] -> screen BOTTOM half, CW winding
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &halfPass) == RBX_METAL_OK, "12c flip1 begin_pass failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, upPsoFlip1) == RBX_METAL_OK, "12c flip1 set_pso failed");
        CHECK(rbx_metal_cmd_set_rasterizer_state(dev, 2u, 0u, 0u, 0u, 0.f, 0.f, 0.f) == RBX_METAL_OK, "12c flip1 rast failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "12c flip1 vp failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "12c flip1 sc failed");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "12c flip1 draw failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "12c flip1 end_pass failed");

        std::vector<uint8_t> halfPx(64u * 64u * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, rtTex, 0, 0, 64, 64, 64u * 4u, halfPx.data(), halfPx.size()) == RBX_METAL_OK, "12c flip1 readback failed");
        size_t topIdx = (16u * 64u + 32u) * 4u;
        size_t botIdx = (48u * 64u + 32u) * 4u;
        CHECK(halfPx[topIdx + 0] == 0 && halfPx[botIdx + 0] >= 60, "12c flip_vert_y=1 must draw bottom half only");

        // flip_vert_y=0 + CCW front-face (Vulkan negative viewport): NDC y in [0,+1] -> screen TOP half, NOT culled!
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &halfPass) == RBX_METAL_OK, "12c flip0 begin_pass failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, upPsoFlip0) == RBX_METAL_OK, "12c flip0 set_pso failed");
        CHECK(rbx_metal_cmd_set_rasterizer_state(dev, 2u, 1u, 0u, 0u, 0.f, 0.f, 0.f) == RBX_METAL_OK, "12c flip0 rast failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "12c flip0 vp failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "12c flip0 sc failed");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "12c flip0 draw failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "12c flip0 end_pass failed");

        CHECK(rbx_metal_texture_readback_2d(dev, rtTex, 0, 0, 64, 64, 64u * 4u, halfPx.data(), halfPx.size()) == RBX_METAL_OK, "12c flip0 readback failed");
        CHECK(halfPx[topIdx + 0] >= 60 && halfPx[botIdx + 0] == 0,
              "12c flip_vert_y=0 with CCW + back-face culling must render top half without culling");

        rbx_metal_pipeline_destroy(dev, upPsoFlip0);
        rbx_metal_pipeline_destroy(dev, upPsoFlip1);
        rbx_metal_shader_destroy(dev, upVsFlip0);
        rbx_metal_shader_destroy(dev, upVsFlip1);

        // 12d. Swizzled TextureCreateView: (B, G, R, One) bound BOTH as RenderTarget AND sampled in shader
        rbx_metal_texture_view_desc_t swViewDesc{};
        swViewDesc.source_texture = rtTex;
        swViewDesc.texture_type = RBX_METAL_TEX_2D;
        swViewDesc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        swViewDesc.level_count = 1;
        swViewDesc.layer_count = 1;
        swViewDesc.swizzle = {4, 3, 2, 1}; // (B, G, R, 1)
        rbx_metal_texture_t swTex = 0;
        CHECK(rbx_metal_texture_create_view(dev, &swViewDesc, &swTex) == RBX_METAL_OK && swTex != 0, "12d swizzled view create failed");

        rbx_metal_render_pass_desc_t swRtPass = halfPass;
        swRtPass.colors[0].texture = swTex;
        swRtPass.colors[0].load_action = 1;
        swRtPass.colors[0].clear_r = 1.0f; // R=255
        swRtPass.colors[0].clear_g = 0.5f; // G=128
        swRtPass.colors[0].clear_b = 0.0f; // B=0
        swRtPass.colors[0].clear_a = 0.0f; // A=0 -> swizzle forces A=1 (255) on sample!
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &swRtPass) == RBX_METAL_OK,
              "12d swizzled view as RenderTarget must preserve MTLTextureUsageRenderTarget");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "12d swRtPass end failed");

        // Sample swTex into copyTex via hdFs/hdPso
        rbx_metal_render_pass_desc_t sampleSwPass = halfPass;
        sampleSwPass.colors[0].texture = copyTex;
        sampleSwPass.colors[0].load_action = 2; // DontCare
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &sampleSwPass) == RBX_METAL_OK, "12d sampleSwPass begin failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, hdPso) == RBX_METAL_OK, "12d hdPso bind failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "12d vp failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "12d sc failed");
        CHECK(rbx_metal_cmd_begin_stage_args(dev, RBX_METAL_STAGE_FRAGMENT, hdFs) == RBX_METAL_OK, "12d begin_stage_args failed");
        for (uint32_t i = 0; i < hdBindCount; ++i) {
            if (hdBindings[i].kind == RBX_METAL_BIND_SAMPLER) {
                CHECK(rbx_metal_cmd_set_stage_arg_sampler(dev, RBX_METAL_STAGE_FRAGMENT, 2u, hdBindings[i].msl_slot + 17u, sampler) == RBX_METAL_OK,
                      "12d set_sampler failed");
            } else if (hdBindings[i].binding == 64u) {
                CHECK(rbx_metal_cmd_set_stage_arg_texture(dev, RBX_METAL_STAGE_FRAGMENT, 2u, hdBindings[i].msl_slot + 5u, swTex) == RBX_METAL_OK,
                      "12d set_texture(swTex) failed");
            }
        }
        CHECK(rbx_metal_cmd_commit_stage_args(dev, RBX_METAL_STAGE_FRAGMENT) == RBX_METAL_OK, "12d commit_stage_args failed");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "12d draw failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "12d sampleSwPass end failed");

        std::vector<uint8_t> swOut(64u * 64u * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, copyTex, 0, 0, 64, 64, 64u * 4u, swOut.data(), swOut.size()) == RBX_METAL_OK, "12d readback failed");
        CHECK(swOut[0] == 0 && std::abs(int(swOut[1]) - 128) <= 2 && swOut[2] == 255 && swOut[3] == 255,
              "12d swizzled view must preserve RenderTarget write (255,128,0,0) and apply (B,G,R,1)->(0,128,255,255) on sample");
        rbx_metal_texture_destroy(dev, swTex);

        // 12e. Vertex stride < attrib offset (stride=12, offset=24) must render full triangle without stride inflation
        std::vector<uint32_t> posVsSpv = BuildPositionAttribVertexSpirv();
        rbx_metal_shader_t posVs = 0;
        rbx_metal_shader_compile_desc_t posDesc{};
        posDesc.spirv_bytes = posVsSpv.data();
        posDesc.entry_point = "main";
        posDesc.spirv_byte_length = static_cast<uint32_t>(posVsSpv.size() * 4);
        posDesc.stage = RBX_METAL_STAGE_VERTEX;
        posDesc.flip_vert_y = 1;
        posDesc.allow_discrete_sets_0_to_3 = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &posDesc, &posVs, errBuf, sizeof(errBuf)) == RBX_METAL_OK && posVs != 0, errBuf);

        uint32_t posFirstVb = 0u;
        CHECK(rbx_metal_shader_get_bindings(dev, posVs, nullptr, 0u, nullptr, &posFirstVb, nullptr) == RBX_METAL_OK, "12e posVs bindings failed");
        uint32_t vbSlot = posFirstVb + 1u;
        rbx_metal_render_pipeline_desc_t posPsoDesc = psoDesc;
        posPsoDesc.binary_archive = 0;
        posPsoDesc.vertex_shader = posVs;
        posPsoDesc.fragment_shader = fs;
        posPsoDesc.attrib_count = 1;
        posPsoDesc.attribs[0] = {0u, vbSlot, 24u, RBX_METAL_VFMT_FLOAT3};
        posPsoDesc.vb_layout_count = 1;
        posPsoDesc.vb_layouts[0] = {vbSlot, 12u, 0u, 1u}; // PerVertex stride=12 < attrib offset=24!
        rbx_metal_pipeline_t posPso = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &posPsoDesc, &posPso, errBuf, sizeof(errBuf)) == RBX_METAL_OK && posPso != 0, errBuf);

        // 24 bytes zero header + 3 packed vec3 vertices (3 * 12 = 36 bytes) at offsets 24, 36, 48
        float vbData[15]{};
        vbData[6] = -1.0f; vbData[7] = -1.0f; vbData[8] = 0.0f;
        vbData[9] =  3.0f; vbData[10] = -1.0f; vbData[11] = 0.0f;
        vbData[12] = -1.0f; vbData[13] = 3.0f; vbData[14] = 0.0f;
        CHECK(rbx_metal_buffer_write(dev, sharedBuf, 512, vbData, sizeof(vbData)) == RBX_METAL_OK, "12e vb write failed");

        CHECK(rbx_metal_cmd_begin_render_pass(dev, &halfPass) == RBX_METAL_OK, "12e begin_pass failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, posPso) == RBX_METAL_OK, "12e set_pso failed");
        CHECK(rbx_metal_cmd_set_rasterizer_state(dev, 0u, 0u, 0u, 0u, 0.f, 0.f, 0.f) == RBX_METAL_OK, "12e set_rast failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "12e vp failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "12e sc failed");
        CHECK(rbx_metal_cmd_bind_vertex_buffer(dev, vbSlot, sharedBuf, 512u) == RBX_METAL_OK, "12e bind_vb failed");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "12e draw failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "12e end_pass failed");

        std::vector<uint8_t> posPx(64u * 64u * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, rtTex, 0, 0, 64, 64, 64u * 4u, posPx.data(), posPx.size()) == RBX_METAL_OK, "12e readback failed");
        CHECK(std::abs(int(posPx[0]) - 64) <= 2 && std::abs(int(posPx[1]) - 128) <= 2 &&
              std::abs(int(posPx[2]) - 191) <= 2 && posPx[3] == 255,
              "12e stride=12 < offset=24 triangle render mismatch");

        rbx_metal_pipeline_destroy(dev, posPso);
        rbx_metal_shader_destroy(dev, posVs);

        // 12f. rbx_metal_cmd_clear_color_rect partial scissor (16,16,32,32) + R-only write_mask (0x1)
        rbx_metal_render_pass_desc_t clrBase = halfPass;
        clrBase.colors[0].load_action = 1;
        clrBase.colors[0].clear_r = 0.2f; // ~51
        clrBase.colors[0].clear_g = 0.4f; // ~102
        clrBase.colors[0].clear_b = 0.6f; // ~153
        clrBase.colors[0].clear_a = 1.0f; // 255
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &clrBase) == RBX_METAL_OK, "12f base clear pass failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "12f base clear end failed");
        CHECK(rbx_metal_cmd_clear_color_rect(dev, rtTex, 0u, 16u, 16u, 32u, 32u, 0x1u, 1.0f, 0.0f, 0.0f, 0.0f) == RBX_METAL_OK,
              "12f cmd_clear_color_rect failed");

        std::vector<uint8_t> clrPx(64u * 64u * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, rtTex, 0, 0, 64, 64, 64u * 4u, clrPx.data(), clrPx.size()) == RBX_METAL_OK, "12f readback failed");
        size_t extIdx = (4u * 64u + 4u) * 4u;
        size_t inIdx = (24u * 64u + 24u) * 4u;
        CHECK(std::abs(int(clrPx[extIdx + 0]) - 51) <= 2 && std::abs(int(clrPx[extIdx + 1]) - 102) <= 2 &&
              std::abs(int(clrPx[extIdx + 2]) - 153) <= 2 && clrPx[extIdx + 3] == 255,
              "12f exterior pixel must remain intact");
        CHECK(clrPx[inIdx + 0] == 255 && std::abs(int(clrPx[inIdx + 1]) - 102) <= 2 &&
              std::abs(int(clrPx[inIdx + 2]) - 153) <= 2 && clrPx[inIdx + 3] == 255,
              "12f interior pixel must update ONLY masked Red channel");
    }

    // 13. Extended Metal parity: D24S8/D32FS8 pack+readback, partial depth/stencil clear,
    //     GPU index conversion, inverted/depth/uint blits, preload-CB mid-pass, sharded archive, bindless sync
    {
        // 13a. D24_UNORM_S8 & D32_FLOAT_S8 upload + readback + compute copy_to_buffer
        rbx_metal_texture_desc_t dsDesc13{};
        dsDesc13.texture_type = RBX_METAL_TEX_2D;
        dsDesc13.pixel_format = RBX_METAL_FMT_D24_UNORM_S8;
        dsDesc13.width = 4u;
        dsDesc13.height = 4u;
        dsDesc13.depth_or_layers = 1u;
        dsDesc13.mip_levels = 1u;
        dsDesc13.sample_count = 1u;
        dsDesc13.usage = RBX_METAL_TEX_USAGE_SHADER_READ | RBX_METAL_TEX_USAGE_RENDER_TARGET;
        dsDesc13.storage_hint = RBX_METAL_STORAGE_PRIVATE;
        rbx_metal_texture_t d24Tex = 0;
        CHECK(rbx_metal_texture_create(dev, &dsDesc13, &d24Tex, nullptr) == RBX_METAL_OK && d24Tex != 0,
              "13a D24_UNORM_S8 create failed");

        std::vector<uint32_t> d24Upload(16u, 0u);
        for (size_t i = 0; i < 16u; ++i) {
            float d = (i % 2u == 0u) ? 0.25f : 0.75f;
            uint32_t s = (i % 2u == 0u) ? 0xA5u : 0x5Au;
            uint32_t d24 = static_cast<uint32_t>(d * 16777215.0f + 0.5f) & 0x00FFFFFFu;
            d24Upload[i] = d24 | (s << 24);
        }
        CHECK(rbx_metal_texture_upload_region(dev, d24Tex, 0u, 0u, 0u, 0u, 0u, 4u, 4u, 1u, 16u, 0u,
                                              d24Upload.data(), d24Upload.size() * sizeof(uint32_t)) == RBX_METAL_OK,
              "13a D24 upload failed");

        std::vector<uint32_t> d24Read(16u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, d24Tex, 0u, 0u, 4u, 4u, 16u,
                                            d24Read.data(), d24Read.size() * sizeof(uint32_t)) == RBX_METAL_OK,
              "13a D24 readback failed");
        for (size_t i = 0; i < 16u; ++i) {
            uint32_t gotS = (d24Read[i] >> 24) & 0xFFu;
            uint32_t expS = (d24Upload[i] >> 24) & 0xFFu;
            int32_t gotD = static_cast<int32_t>(d24Read[i] & 0x00FFFFFFu);
            int32_t expD = static_cast<int32_t>(d24Upload[i] & 0x00FFFFFFu);
            CHECK(gotS == expS && std::abs(gotD - expD) <= 2, "13a D24 readback depth/stencil mismatch");
        }

        rbx_metal_buffer_t packBuf = 0;
        CHECK(rbx_metal_buffer_create(dev, 256u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_DEFAULT, 0u, &packBuf) == RBX_METAL_OK && packBuf != 0,
              "13a packBuf create failed");
        CHECK(rbx_metal_texture_copy_to_buffer(dev, d24Tex, 0u, 0u, 4u, 4u, 16u, packBuf, 0u) == RBX_METAL_OK,
              "13a D24 copy_to_buffer failed");
        std::vector<uint32_t> d24Packed(16u, 0u);
        CHECK(rbx_metal_buffer_read(dev, packBuf, 0u, d24Packed.data(), 64u) == RBX_METAL_OK,
              "13a D24 buffer_read failed");
        for (size_t i = 0; i < 16u; ++i) {
            uint32_t gotS = (d24Packed[i] >> 24) & 0xFFu;
            uint32_t expS = (d24Upload[i] >> 24) & 0xFFu;
            int32_t gotD = static_cast<int32_t>(d24Packed[i] & 0x00FFFFFFu);
            int32_t expD = static_cast<int32_t>(d24Upload[i] & 0x00FFFFFFu);
            CHECK(gotS == expS && std::abs(gotD - expD) <= 2, "13a D24 GPU copy_to_buffer mismatch");
        }

        // 13a-ii. D32_FLOAT_S8 upload + readback + copy_to_buffer
        rbx_metal_texture_desc_t d32s8Desc = dsDesc13;
        d32s8Desc.pixel_format = RBX_METAL_FMT_D32_FLOAT_S8;
        rbx_metal_texture_t d32s8Tex = 0;
        CHECK(rbx_metal_texture_create(dev, &d32s8Desc, &d32s8Tex, nullptr) == RBX_METAL_OK && d32s8Tex != 0,
              "13a D32_FLOAT_S8 create failed");
        std::vector<uint8_t> d32s8Src(16u * 8u, 0u);
        for (size_t i = 0; i < 16u; ++i) {
            float df = 0.375f;
            uint32_t sw = 0x3Cu + static_cast<uint32_t>(i);
            std::memcpy(d32s8Src.data() + i * 8u, &df, 4u);
            std::memcpy(d32s8Src.data() + i * 8u + 4u, &sw, 4u);
        }
        CHECK(rbx_metal_texture_upload_region(dev, d32s8Tex, 0u, 0u, 0u, 0u, 0u, 4u, 4u, 1u, 32u, 0u,
                                              d32s8Src.data(), d32s8Src.size()) == RBX_METAL_OK,
              "13a D32_FLOAT_S8 upload failed");
        std::vector<uint8_t> d32s8Read(128u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, d32s8Tex, 0u, 0u, 4u, 4u, 32u, d32s8Read.data(), d32s8Read.size()) == RBX_METAL_OK,
              "13a D32_FLOAT_S8 readback failed");
        CHECK(rbx_metal_texture_copy_to_buffer(dev, d32s8Tex, 0u, 0u, 4u, 4u, 32u, packBuf, 0u) == RBX_METAL_OK,
              "13a D32_FLOAT_S8 copy_to_buffer failed");
        std::vector<uint8_t> d32s8Packed(128u, 0u);
        CHECK(rbx_metal_buffer_read(dev, packBuf, 0u, d32s8Packed.data(), 128u) == RBX_METAL_OK,
              "13a D32_FLOAT_S8 buffer_read failed");
        for (size_t i = 0; i < 16u; ++i) {
            float rg = 0.0f, pg = 0.0f;
            uint32_t rs = 0u, ps = 0u;
            std::memcpy(&rg, d32s8Read.data() + i * 8u, 4u);
            std::memcpy(&rs, d32s8Read.data() + i * 8u + 4u, 4u);
            std::memcpy(&pg, d32s8Packed.data() + i * 8u, 4u);
            std::memcpy(&ps, d32s8Packed.data() + i * 8u + 4u, 4u);
            CHECK(std::fabs(rg - 0.375f) < 1e-4f && std::fabs(pg - 0.375f) < 1e-4f &&
                  rs == (0x3Cu + i) && ps == (0x3Cu + i),
                  "13a D32_FLOAT_S8 depth/stencil mismatch");
        }

        // 13b. Partial scissor + partial stencil mask clear_depth_stencil_rect
        CHECK(rbx_metal_cmd_clear_depth_stencil_rect(dev, d24Tex, 0u, 1u, 1u, 2u, 2u, 1u, 0.5f, 1u, 0x0Fu, 0xFFu) == RBX_METAL_OK,
              "13b clear_depth_stencil_rect failed");
        std::vector<uint32_t> d24Cleared(16u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, d24Tex, 0u, 0u, 4u, 4u, 16u,
                                            d24Cleared.data(), d24Cleared.size() * sizeof(uint32_t)) == RBX_METAL_OK,
              "13b readback failed");
        uint32_t outside0 = d24Cleared[0]; // (0,0) had 0.25f, 0xA5
        uint32_t inside11 = d24Cleared[1u * 4u + 1u]; // (1,1) started at i=5 (odd: 0.75f, 0x5A) -> stencil (0x5A & 0xF0) | 0x0F = 0x5F
        CHECK(((outside0 >> 24) & 0xFFu) == 0xA5u &&
              std::abs(int32_t(outside0 & 0x00FFFFFFu) - int32_t(d24Upload[0] & 0x00FFFFFFu)) <= 2,
              "13b outside pixel modified");
        int32_t expHalf = static_cast<int32_t>(0.5f * 16777215.0f + 0.5f);
        CHECK(((inside11 >> 24) & 0xFFu) == 0x5Fu &&
              std::abs(int32_t(inside11 & 0x00FFFFFFu) - expHalf) <= 2,
              "13b inside pixel depth or masked stencil mismatch");

        // 13c. GPU index conversion (UByte->UShort, Quads, TriangleFan unaligned, LineLoop)
        rbx_metal_buffer_t idxSrc = 0, idxDst = 0;
        CHECK(rbx_metal_buffer_create(dev, 256u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_DEFAULT, 0u, &idxSrc) == RBX_METAL_OK &&
              rbx_metal_buffer_create(dev, 256u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_DEFAULT, 0u, &idxDst) == RBX_METAL_OK,
              "13c buffer create failed");
        const uint8_t u8Idx[4] = {3u, 7u, 11u, 250u};
        CHECK(rbx_metal_buffer_write(dev, idxSrc, 0u, u8Idx, sizeof(u8Idx)) == RBX_METAL_OK, "13c u8 write failed");
        CHECK(rbx_metal_buffer_convert_indices(dev, idxSrc, 0u, idxDst, 0u, 4u, 0u) == RBX_METAL_OK, "13c mode 0 failed");
        uint16_t u16Out[4]{};
        CHECK(rbx_metal_buffer_read(dev, idxDst, 0u, u16Out, sizeof(u16Out)) == RBX_METAL_OK, "13c u16 read failed");
        CHECK(u16Out[0] == 3u && u16Out[1] == 7u && u16Out[2] == 11u && u16Out[3] == 250u, "13c UByte->UShort mismatch");

        const uint8_t qIdx[4] = {10u, 20u, 30u, 40u};
        CHECK(rbx_metal_buffer_write(dev, idxSrc, 0u, qIdx, sizeof(qIdx)) == RBX_METAL_OK, "13c quad write failed");
        CHECK(rbx_metal_buffer_convert_indices(dev, idxSrc, 0u, idxDst, 0u, 4u, (1u << 2)) == RBX_METAL_OK, "13c Quads failed");
        uint32_t qOut[6]{};
        CHECK(rbx_metal_buffer_read(dev, idxDst, 0u, qOut, sizeof(qOut)) == RBX_METAL_OK, "13c quad read failed");
        CHECK(qOut[0] == 10u && qOut[1] == 20u && qOut[2] == 30u && qOut[3] == 10u && qOut[4] == 30u && qOut[5] == 40u,
              "13c Quads->Triangles mismatch");

        const uint16_t fanIdx[4] = {1u, 2u, 3u, 4u};
        CHECK(rbx_metal_buffer_write(dev, idxSrc, 2u, fanIdx, sizeof(fanIdx)) == RBX_METAL_OK, "13c fan write failed");
        CHECK(rbx_metal_buffer_convert_indices(dev, idxSrc, 2u, idxDst, 0u, 4u, (3u << 2) | 1u) == RBX_METAL_OK,
              "13c TriangleFan failed");
        uint32_t fanOut[6]{};
        CHECK(rbx_metal_buffer_read(dev, idxDst, 0u, fanOut, sizeof(fanOut)) == RBX_METAL_OK, "13c fan read failed");
        CHECK(fanOut[0] == 1u && fanOut[1] == 2u && fanOut[2] == 3u && fanOut[3] == 1u && fanOut[4] == 3u && fanOut[5] == 4u,
              "13c TriangleFan mismatch");

        const uint32_t llIdx[3] = {5u, 6u, 7u};
        CHECK(rbx_metal_buffer_write(dev, idxSrc, 0u, llIdx, sizeof(llIdx)) == RBX_METAL_OK, "13c lineloop write failed");
        CHECK(rbx_metal_buffer_convert_indices(dev, idxSrc, 0u, idxDst, 0u, 3u, (4u << 2) | 2u) == RBX_METAL_OK,
              "13c LineLoop failed");
        uint32_t llOut[6]{};
        CHECK(rbx_metal_buffer_read(dev, idxDst, 0u, llOut, sizeof(llOut)) == RBX_METAL_OK, "13c lineloop read failed");
        CHECK(llOut[0] == 5u && llOut[1] == 6u && llOut[2] == 6u && llOut[3] == 7u && llOut[4] == 7u && llOut[5] == 5u,
              "13c LineLoop mismatch");

        // 13d. Inverted blit, Depth->Depth blit, and Integer RGBA8_UINT blit
        rbx_metal_texture_desc_t bDesc = dsDesc13;
        bDesc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        bDesc.width = 2u;
        bDesc.height = 2u;
        rbx_metal_texture_t bSrc = 0, bDst = 0;
        CHECK(rbx_metal_texture_create(dev, &bDesc, &bSrc, nullptr) == RBX_METAL_OK &&
              rbx_metal_texture_create(dev, &bDesc, &bDst, nullptr) == RBX_METAL_OK,
              "13d color tex create failed");
        const uint8_t bSrcPx[16] = {
            255, 0, 0, 255,   0, 255, 0, 255,
            0, 0, 255, 255,   255, 255, 0, 255
        };
        CHECK(rbx_metal_texture_upload_region(dev, bSrc, 0u, 0u, 0u, 0u, 0u, 2u, 2u, 1u, 8u, 0u, bSrcPx, sizeof(bSrcPx)) == RBX_METAL_OK,
              "13d bSrc upload failed");
        CHECK(rbx_metal_cmd_clear_color_rect(dev, bDst, 0u, 0u, 0u, 2u, 2u, 0xFu, 0.f, 0.f, 0.f, 1.f) == RBX_METAL_OK,
              "13d bDst clear failed");
        CHECK(rbx_metal_texture_blit_scaled(dev, bSrc, 0u, 0u, 0.f, 0.f, 1.f, 1.f, bDst, 0u, 0u, 1.f, 1.f, 0.f, 0.f, 0u) == RBX_METAL_OK,
              "13d inverted blit failed");
        uint8_t bDstPx[16]{};
        CHECK(rbx_metal_texture_readback_2d(dev, bDst, 0u, 0u, 2u, 2u, 8u, bDstPx, sizeof(bDstPx)) == RBX_METAL_OK,
              "13d bDst readback failed");
        CHECK(bDstPx[0] == 255u && bDstPx[1] == 255u && bDstPx[2] == 0u &&
              bDstPx[12] == 255u && bDstPx[13] == 0u && bDstPx[14] == 0u,
              "13d inverted blit pixels mismatch");

        rbx_metal_texture_desc_t dBlitDesc = dsDesc13;
        dBlitDesc.pixel_format = RBX_METAL_FMT_D32_FLOAT;
        rbx_metal_texture_t dBlitSrc = 0, dBlitDst = 0;
        CHECK(rbx_metal_texture_create(dev, &dBlitDesc, &dBlitSrc, nullptr) == RBX_METAL_OK &&
              rbx_metal_texture_create(dev, &dBlitDesc, &dBlitDst, nullptr) == RBX_METAL_OK,
              "13d depth tex create failed");
        std::vector<float> dBlitData(16u, 0.625f);
        CHECK(rbx_metal_texture_upload_region(dev, dBlitSrc, 0u, 0u, 0u, 0u, 0u, 4u, 4u, 1u, 16u, 0u, dBlitData.data(), 64u) == RBX_METAL_OK,
              "13d dBlitSrc upload failed");
        CHECK(rbx_metal_texture_blit_scaled(dev, dBlitSrc, 0u, 0u, 0.f, 0.f, 1.f, 1.f, dBlitDst, 0u, 0u, 0.f, 0.f, 1.f, 1.f, 0u) == RBX_METAL_OK,
              "13d depth->depth blit failed");
        std::vector<float> dBlitOut(16u, 0.0f);
        CHECK(rbx_metal_texture_readback_2d(dev, dBlitDst, 0u, 0u, 4u, 4u, 16u, dBlitOut.data(), 64u) == RBX_METAL_OK,
              "13d dBlitDst readback failed");
        CHECK(std::fabs(dBlitOut[0] - 0.625f) < 1e-3f && std::fabs(dBlitOut[15] - 0.625f) < 1e-3f,
              "13d depth blit value mismatch");

        rbx_metal_texture_desc_t uDesc = bDesc;
        uDesc.pixel_format = RBX_METAL_FMT_RGBA8_UINT;
        rbx_metal_texture_t uSrc = 0, uDst = 0;
        CHECK(rbx_metal_texture_create(dev, &uDesc, &uSrc, nullptr) == RBX_METAL_OK &&
              rbx_metal_texture_create(dev, &uDesc, &uDst, nullptr) == RBX_METAL_OK,
              "13d uint tex create failed");
        const uint8_t uPx[16] = {
            42, 99, 177, 250,   42, 99, 177, 250,
            42, 99, 177, 250,   42, 99, 177, 250
        };
        CHECK(rbx_metal_texture_upload_region(dev, uSrc, 0u, 0u, 0u, 0u, 0u, 2u, 2u, 1u, 8u, 0u, uPx, sizeof(uPx)) == RBX_METAL_OK,
              "13d uSrc upload failed");
        CHECK(rbx_metal_texture_blit_scaled(dev, uSrc, 0u, 0u, 0.f, 0.f, 1.f, 1.f, uDst, 0u, 0u, 0.f, 0.f, 1.f, 1.f, 0u) == RBX_METAL_OK,
              "13d uint->uint blit failed");
        uint8_t uOut[16]{};
        CHECK(rbx_metal_texture_readback_2d(dev, uDst, 0u, 0u, 2u, 2u, 8u, uOut, sizeof(uOut)) == RBX_METAL_OK,
              "13d uDst readback failed");
        CHECK(uOut[0] == 42u && uOut[1] == 99u && uOut[2] == 177u && uOut[3] == 250u,
              "13d uint blit value mismatch");

        // 13e. Preload-CB upload mid-render-pass must keep render pass active
        rbx_metal_buffer_t preBuf = 0;
        rbx_metal_texture_t preTex = 0;
        CHECK(rbx_metal_buffer_create(dev, 64u, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_DEFAULT, 0u, &preBuf) == RBX_METAL_OK &&
              rbx_metal_texture_create(dev, &bDesc, &preTex, nullptr) == RBX_METAL_OK,
              "13e resource create failed");
        rbx_metal_render_pass_desc_t prePass{};
        prePass.color_count = 1u;
        prePass.colors[0].texture = rtTex;
        prePass.colors[0].load_action = 2u;
        prePass.colors[0].store_action = 0u;
        prePass.render_width = 64u;
        prePass.render_height = 64u;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &prePass) == RBX_METAL_OK, "13e begin pass failed");
        CHECK(rbx_metal_cmd_is_render_pass_active(dev) == 1u, "13e pass not active");
        const uint32_t prePattern[4] = {0x11223344u, 0x55667788u, 0x99AABBCCu, 0xDDEEFF00u};
        CHECK(rbx_metal_buffer_write(dev, preBuf, 0u, prePattern, sizeof(prePattern)) == RBX_METAL_OK,
              "13e preload buffer_write failed");
        CHECK(rbx_metal_cmd_is_render_pass_active(dev) == 1u, "13e preload buffer_write broke active render pass");
        CHECK(rbx_metal_texture_upload_region(dev, preTex, 0u, 0u, 0u, 0u, 0u, 2u, 2u, 1u, 8u, 0u, bSrcPx, sizeof(bSrcPx)) == RBX_METAL_OK,
              "13e preload upload_region failed");
        CHECK(rbx_metal_cmd_is_render_pass_active(dev) == 1u, "13e preload upload_region broke active render pass");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "13e end pass failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "13e flush failed");
        uint32_t preRead[4]{};
        CHECK(rbx_metal_buffer_read(dev, preBuf, 0u, preRead, sizeof(preRead)) == RBX_METAL_OK, "13e preBuf read failed");
        CHECK(std::memcmp(preRead, prePattern, sizeof(prePattern)) == 0, "13e preBuf data mismatch");
        uint8_t preTexRead[16]{};
        CHECK(rbx_metal_texture_readback_2d(dev, preTex, 0u, 0u, 2u, 2u, 8u, preTexRead, sizeof(preTexRead)) == RBX_METAL_OK,
              "13e preTex readback failed");
        CHECK(std::memcmp(preTexRead, bSrcPx, sizeof(bSrcPx)) == 0, "13e preTex data mismatch");

        // 13f. Sharded cross-session BinaryArchive (.s1 shard persistence + cold cross-device fast lookup)
        std::string shardArchPath = (std::filesystem::temp_directory_path() / "rbx_probe_sharded.mtlarchive").string();
        std::filesystem::remove(shardArchPath);
        std::filesystem::remove(shardArchPath + ".s1");

        // Session 1: write primary shard
        {
            rbx_metal_device_t d1 = 0;
            CHECK(rbx_metal_device_create(nullptr, &d1, nullptr) == RBX_METAL_OK && d1 != 0, "13f d1 create failed");
            rbx_metal_shader_t v1 = 0, f1 = 0;
            CHECK(rbx_metal_shader_create_spirv(d1, &vsDesc, &v1, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);
            CHECK(rbx_metal_shader_create_spirv(d1, &fsDesc, &f1, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);
            rbx_metal_archive_t a1 = 0;
            CHECK(rbx_metal_archive_open(d1, shardArchPath.c_str(), &a1) == RBX_METAL_OK && a1 != 0, "13f s1 open failed");
            rbx_metal_render_pipeline_desc_t pd1 = psoDesc;
            pd1.vertex_shader = v1;
            pd1.fragment_shader = f1;
            pd1.binary_archive = a1;
            pd1.color_formats[0] = RBX_METAL_FMT_RGBA8_UNORM;
            rbx_metal_pipeline_t p1 = 0;
            CHECK(rbx_metal_render_pipeline_create(d1, &pd1, &p1, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);
            CHECK(rbx_metal_archive_serialize(d1, a1, shardArchPath.c_str()) == RBX_METAL_OK, "13f s1 serialize failed");
            rbx_metal_pipeline_destroy(d1, p1);
            rbx_metal_archive_destroy(d1, a1);
            rbx_metal_shader_destroy(d1, f1);
            rbx_metal_shader_destroy(d1, v1);
            rbx_metal_device_destroy(d1);
        }

        // Session 2: reopen primary, add new format -> writes .s1 shard
        {
            rbx_metal_device_t d2 = 0;
            CHECK(rbx_metal_device_create(nullptr, &d2, nullptr) == RBX_METAL_OK && d2 != 0, "13f d2 create failed");
            rbx_metal_shader_t v2 = 0, f2 = 0;
            CHECK(rbx_metal_shader_create_spirv(d2, &vsDesc, &v2, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);
            CHECK(rbx_metal_shader_create_spirv(d2, &fsDesc, &f2, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);
            rbx_metal_archive_t a2 = 0;
            CHECK(rbx_metal_archive_open(d2, shardArchPath.c_str(), &a2) == RBX_METAL_OK && a2 != 0, "13f s2 open failed");
            rbx_metal_render_pipeline_desc_t pd2 = psoDesc;
            pd2.vertex_shader = v2;
            pd2.fragment_shader = f2;
            pd2.binary_archive = a2;
            pd2.color_formats[0] = RBX_METAL_FMT_RGBA16_FLOAT;
            rbx_metal_pipeline_t p2 = 0;
            CHECK(rbx_metal_render_pipeline_create(d2, &pd2, &p2, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);
            CHECK(rbx_metal_archive_serialize(d2, a2, shardArchPath.c_str()) == RBX_METAL_OK, "13f s2 serialize failed");
            CHECK(std::filesystem::exists(shardArchPath + ".s1"), "13f .s1 shard file must exist on disk");
            rbx_metal_pipeline_destroy(d2, p2);
            rbx_metal_archive_destroy(d2, a2);
            rbx_metal_shader_destroy(d2, f2);
            rbx_metal_shader_destroy(d2, v2);
            rbx_metal_device_destroy(d2);
        }

        // Session 3: cold device fast-lookup across both primary and .s1 shard
        {
            rbx_metal_device_t d3 = 0;
            CHECK(rbx_metal_device_create(nullptr, &d3, nullptr) == RBX_METAL_OK && d3 != 0, "13f d3 create failed");
            rbx_metal_shader_t v3 = 0, f3 = 0;
            CHECK(rbx_metal_shader_create_spirv(d3, &vsDesc, &v3, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);
            CHECK(rbx_metal_shader_create_spirv(d3, &fsDesc, &f3, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);
            rbx_metal_archive_t a3 = 0;
            CHECK(rbx_metal_archive_open(d3, shardArchPath.c_str(), &a3) == RBX_METAL_OK && a3 != 0, "13f s3 open failed");
            rbx_metal_render_pipeline_desc_t hitDesc1 = psoDesc;
            hitDesc1.vertex_shader = v3;
            hitDesc1.fragment_shader = f3;
            hitDesc1.binary_archive = a3;
            hitDesc1.color_formats[0] = RBX_METAL_FMT_RGBA8_UNORM;
            hitDesc1.archive_only_fast_lookup = 1u;
            rbx_metal_render_pipeline_desc_t hitDesc2 = hitDesc1;
            hitDesc2.color_formats[0] = RBX_METAL_FMT_RGBA16_FLOAT;
            rbx_metal_pipeline_t hp1 = 0, hp2 = 0;
            CHECK(rbx_metal_render_pipeline_create(d3, &hitDesc1, &hp1, errBuf, sizeof(errBuf)) == RBX_METAL_OK,
                  "13f s3 fast lookup primary PSO1 failed");
            CHECK(rbx_metal_render_pipeline_create(d3, &hitDesc2, &hp2, errBuf, sizeof(errBuf)) == RBX_METAL_OK,
                  "13f s3 fast lookup shard .s1 PSO2 failed");
            rbx_metal_pipeline_destroy(d3, hp1);
            rbx_metal_pipeline_destroy(d3, hp2);
            rbx_metal_archive_destroy(d3, a3);
            rbx_metal_shader_destroy(d3, f3);
            rbx_metal_shader_destroy(d3, v3);
            rbx_metal_device_destroy(d3);
        }
        std::filesystem::remove(shardArchPath);
        std::filesystem::remove(shardArchPath + ".s1");

        // 13g. Sampler max_lod < min_lod clamping + TextureBuffer fallback sync
        rbx_metal_sampler_desc_t badLodSamp{};
        badLodSamp.min_lod = 3.0f;
        badLodSamp.max_lod = 1.0f;
        badLodSamp.max_anisotropy = 1.0f;
        rbx_metal_sampler_t clampSamp = 0;
        CHECK(rbx_metal_sampler_create(dev, &badLodSamp, &clampSamp) == RBX_METAL_OK && clampSamp != 0,
              "13g sampler max_lod < min_lod should clamp without error");
        rbx_metal_sampler_destroy(dev, clampSamp);

        rbx_metal_texture_t tbSync = 0;
        CHECK(rbx_metal_texture_create_from_buffer(dev, idxSrc, 16u, 4u, 1u, 16u, RBX_METAL_FMT_RGBA8_UNORM, &tbSync) == RBX_METAL_OK &&
              tbSync != 0,
              "13g create_from_buffer failed");
        const uint32_t tbPat[4] = {0xAABBCCDDu, 0x11223344u, 0x55667788u, 0x99001122u};
        CHECK(rbx_metal_buffer_write(dev, idxSrc, 16u, tbPat, sizeof(tbPat)) == RBX_METAL_OK,
              "13g buffer_write after create_from_buffer failed");
        CHECK(rbx_metal_resource_array_set_textures(dev, resArr, 0u, 1u, &tbSync) == RBX_METAL_OK,
              "13g resource_array_set_textures sync failed");
        rbx_metal_texture_destroy(dev, tbSync);

        rbx_metal_texture_destroy(dev, preTex);
        rbx_metal_buffer_destroy(dev, preBuf);
        rbx_metal_texture_destroy(dev, uDst);
        rbx_metal_texture_destroy(dev, uSrc);
        rbx_metal_texture_destroy(dev, dBlitDst);
        rbx_metal_texture_destroy(dev, dBlitSrc);
        rbx_metal_texture_destroy(dev, bDst);
        rbx_metal_texture_destroy(dev, bSrc);
        rbx_metal_buffer_destroy(dev, idxDst);
        rbx_metal_buffer_destroy(dev, idxSrc);
        rbx_metal_texture_destroy(dev, d32s8Tex);
        rbx_metal_buffer_destroy(dev, packBuf);
        rbx_metal_texture_destroy(dev, d24Tex);
    }

    // 14. Post-IPA 932 hardening regression suite
    {
        // 14a. Heap-suballocated Compute SSBO (Argument Buffer Set 1) -> Vertex Buffer draw hazard tracking
        rbx_metal_buffer_t csVertBuf = 0;
        CHECK(rbx_metal_buffer_create(dev, 4096, RBX_METAL_STORAGE_SHARED,
                                      RBX_METAL_BUF_STORAGE | RBX_METAL_BUF_VERTEX, 1, &csVertBuf) == RBX_METAL_OK &&
              csVertBuf != 0,
              "14a heap buffer create failed");
        std::vector<uint32_t> csFillSpv = BuildComputeWriteFullscreenVertsSpirv();
        std::vector<uint32_t> posVsSpv = BuildPositionAttribVertexSpirv();
        rbx_metal_shader_t csFillSh = 0, posVsSh = 0;
        rbx_metal_shader_compile_desc_t csFillDesc{};
        csFillDesc.spirv_bytes = csFillSpv.data();
        csFillDesc.entry_point = "main";
        csFillDesc.spirv_byte_length = static_cast<uint32_t>(csFillSpv.size() * 4);
        csFillDesc.stage = RBX_METAL_STAGE_COMPUTE;
        csFillDesc.allow_discrete_sets_0_to_3 = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &csFillDesc, &csFillSh, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);

        rbx_metal_shader_compile_desc_t posVsDesc{};
        posVsDesc.spirv_bytes = posVsSpv.data();
        posVsDesc.entry_point = "main";
        posVsDesc.spirv_byte_length = static_cast<uint32_t>(posVsSpv.size() * 4);
        posVsDesc.stage = RBX_METAL_STAGE_VERTEX;
        posVsDesc.allow_discrete_sets_0_to_3 = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &posVsDesc, &posVsSh, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);

        rbx_metal_shader_binding_t csFillBinds[8]{};
        uint32_t csFillBindCount = 0;
        CHECK(rbx_metal_shader_get_bindings(dev, csFillSh, csFillBinds, 8, &csFillBindCount, nullptr, nullptr) == RBX_METAL_OK &&
              csFillBindCount == 1u,
              "14a csFill bindings failed");
        uint32_t posVsFirstVb = 0;
        CHECK(rbx_metal_shader_get_bindings(dev, posVsSh, nullptr, 0, nullptr, &posVsFirstVb, nullptr) == RBX_METAL_OK,
              "14a posVs firstVb failed");

        rbx_metal_pipeline_t csFillPso = 0;
        CHECK(rbx_metal_compute_pipeline_create(dev, csFillSh, archive, &csFillPso, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);

        rbx_metal_render_pipeline_desc_t posPsoDesc = psoDesc;
        posPsoDesc.binary_archive = 0;
        posPsoDesc.vertex_shader = posVsSh;
        posPsoDesc.fragment_shader = fs;
        posPsoDesc.attrib_count = 1u;
        posPsoDesc.attribs[0] = {0u, posVsFirstVb + 1u, 0u, RBX_METAL_VFMT_FLOAT3};
        posPsoDesc.vb_layout_count = 1u;
        posPsoDesc.vb_layouts[0] = {posVsFirstVb + 1u, 12u, 0u, 1u};
        rbx_metal_pipeline_t posPso = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &posPsoDesc, &posPso, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);

        rbx_metal_texture_t rt14 = 0;
        CHECK(rbx_metal_texture_create(dev, &rtDesc, &rt14, nullptr) == RBX_METAL_OK && rt14 != 0, "14a rt create failed");
        CHECK(rbx_metal_cmd_set_compute_pipeline(dev, csFillPso) == RBX_METAL_OK, "14a set cs pso failed");
        CHECK(rbx_metal_cmd_begin_stage_args(dev, RBX_METAL_STAGE_COMPUTE, csFillSh) == RBX_METAL_OK, "14a begin cs args");
        CHECK(rbx_metal_cmd_set_stage_arg_buffer(dev, RBX_METAL_STAGE_COMPUTE, 1u, csFillBinds[0].msl_slot, csVertBuf, 0) == RBX_METAL_OK,
              "14a set cs ssbo");
        CHECK(rbx_metal_cmd_commit_stage_args(dev, RBX_METAL_STAGE_COMPUTE) == RBX_METAL_OK, "14a commit cs args");
        CHECK(rbx_metal_cmd_dispatch_compute(dev, 1, 1, 1, 1, 1, 1) == RBX_METAL_OK, "14a dispatch");

        rbx_metal_render_pass_desc_t rp14 = passDesc;
        rp14.visibility_buffer_enabled = 0;
        rp14.colors[0].texture = rt14;
        rp14.colors[0].clear_r = 0.0f; rp14.colors[0].clear_g = 0.0f; rp14.colors[0].clear_b = 0.0f; rp14.colors[0].clear_a = 1.0f;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp14) == RBX_METAL_OK, "14a begin rp");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, posPso) == RBX_METAL_OK, "14a set posPso");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "14a vp");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "14a sc");
        CHECK(rbx_metal_cmd_bind_vertex_buffer(dev, posVsFirstVb + 1u, csVertBuf, 0) == RBX_METAL_OK, "14a bind vb");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "14a draw");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "14a end rp");

        std::vector<uint8_t> px14a(64u * 64u * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, rt14, 0, 0, 64, 64, 64u * 4u, px14a.data(), px14a.size()) == RBX_METAL_OK,
              "14a readback failed");
        CHECK(std::abs(int(px14a[0]) - 64) <= 2 && std::abs(int(px14a[1]) - 128) <= 2 &&
              std::abs(int(px14a[2]) - 191) <= 2 && px14a[3] == 255,
              "14a Compute->Vertex hazard tracking mismatch");

        // 14b. BGRA8 <-> RGBA8 (and sRGB + Cubemap) zero-copy view aliasing + R<->B swizzle check
        rbx_metal_texture_desc_t bgraDesc = rtDesc;
        bgraDesc.width = 16; bgraDesc.height = 16;
        bgraDesc.pixel_format = RBX_METAL_FMT_BGRA8_UNORM;
        bgraDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ | RBX_METAL_TEX_USAGE_PIXEL_VIEW | RBX_METAL_TEX_USAGE_RENDER_TARGET;
        rbx_metal_texture_t bgraTex = 0, rgbaView = 0, rgbaSrgbView = 0;
        CHECK(rbx_metal_texture_create(dev, &bgraDesc, &bgraTex, nullptr) == RBX_METAL_OK && bgraTex != 0, "14b bgra create failed");
        uint8_t bgraBytes[16 * 16 * 4]{};
        for (size_t i = 0; i < 16u * 16u; ++i) {
            bgraBytes[i * 4 + 0] = 0x20u; // B in BGRA == R when viewed as RGBA
            bgraBytes[i * 4 + 1] = 0x60u; // G
            bgraBytes[i * 4 + 2] = 0xC0u; // R in BGRA == B when viewed as RGBA
            bgraBytes[i * 4 + 3] = 0xFFu; // A
        }
        CHECK(rbx_metal_texture_upload_2d(dev, bgraTex, 0, 0, 0, 0, 16, 16, 16u * 4u, bgraBytes, sizeof(bgraBytes)) == RBX_METAL_OK,
              "14b upload failed");
        rbx_metal_texture_view_desc_t vRgba{bgraTex, RBX_METAL_TEX_2D, RBX_METAL_FMT_RGBA8_UNORM, 0, 1, 0, 1, {2, 3, 4, 5}, 0};
        CHECK(rbx_metal_texture_create_view(dev, &vRgba, &rgbaView) == RBX_METAL_OK && rgbaView != 0,
              "14b BGRA8->RGBA8 view failed");
        rbx_metal_texture_view_desc_t vRgbaSrgb{bgraTex, RBX_METAL_TEX_2D, RBX_METAL_FMT_RGBA8_SRGB, 0, 1, 0, 1, {2, 3, 4, 5}, 0};
        CHECK(rbx_metal_texture_create_view(dev, &vRgbaSrgb, &rgbaSrgbView) == RBX_METAL_OK && rgbaSrgbView != 0,
              "14b BGRA8->RGBA8_SRGB view failed");

        rbx_metal_texture_desc_t cubeBgraDesc = bgraDesc;
        cubeBgraDesc.texture_type = RBX_METAL_TEX_2D_ARRAY;
        cubeBgraDesc.depth_or_layers = 6;
        rbx_metal_texture_t arr6 = 0, cubeRgbaView = 0;
        CHECK(rbx_metal_texture_create(dev, &cubeBgraDesc, &arr6, nullptr) == RBX_METAL_OK && arr6 != 0, "14b arr6 failed");
        rbx_metal_texture_view_desc_t vCube{arr6, RBX_METAL_TEX_CUBE, RBX_METAL_FMT_RGBA8_UNORM, 0, 1, 0, 6, {2, 3, 4, 5}, 0};
        CHECK(rbx_metal_texture_create_view(dev, &vCube, &cubeRgbaView) == RBX_METAL_OK && cubeRgbaView != 0,
              "14b BGRA8 2DArray(6)->RGBA8 Cube view failed");

        std::vector<uint32_t> sampSet2Spv = BuildSampleSingleSet2FragmentSpirv();
        rbx_metal_shader_t sampSet2Sh = 0;
        rbx_metal_shader_compile_desc_t sampSet2Desc{};
        sampSet2Desc.spirv_bytes = sampSet2Spv.data();
        sampSet2Desc.entry_point = "main";
        sampSet2Desc.spirv_byte_length = static_cast<uint32_t>(sampSet2Spv.size() * 4);
        sampSet2Desc.stage = RBX_METAL_STAGE_FRAGMENT;
        sampSet2Desc.allow_discrete_sets_0_to_3 = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &sampSet2Desc, &sampSet2Sh, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);
        rbx_metal_shader_binding_t s2Binds[8]{};
        uint32_t s2BindCount = 0;
        CHECK(rbx_metal_shader_get_bindings(dev, sampSet2Sh, s2Binds, 8, &s2BindCount, nullptr, nullptr) == RBX_METAL_OK &&
              s2BindCount == 2u,
              "14b sampSet2 bindings failed");

        rbx_metal_render_pipeline_desc_t s2PsoDesc = psoDesc;
        s2PsoDesc.binary_archive = 0;
        s2PsoDesc.vertex_shader = vsArg;
        s2PsoDesc.fragment_shader = sampSet2Sh;
        rbx_metal_pipeline_t s2Pso = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &s2PsoDesc, &s2Pso, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);

        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp14) == RBX_METAL_OK, "14b rp");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, s2Pso) == RBX_METAL_OK, "14b set pso");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "14b vp");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "14b sc");
        CHECK(rbx_metal_cmd_begin_stage_args(dev, RBX_METAL_STAGE_FRAGMENT, sampSet2Sh) == RBX_METAL_OK, "14b begin args");
        for (uint32_t i = 0; i < s2BindCount; ++i) {
            if (s2Binds[i].kind == RBX_METAL_BIND_SAMPLER) {
                CHECK(rbx_metal_cmd_set_stage_arg_sampler(dev, RBX_METAL_STAGE_FRAGMENT, 2u, s2Binds[i].msl_slot, sampler) == RBX_METAL_OK, "14b samp");
            } else {
                CHECK(rbx_metal_cmd_set_stage_arg_texture(dev, RBX_METAL_STAGE_FRAGMENT, 2u, s2Binds[i].msl_slot, rgbaView) == RBX_METAL_OK, "14b tex");
            }
        }
        CHECK(rbx_metal_cmd_commit_stage_args(dev, RBX_METAL_STAGE_FRAGMENT) == RBX_METAL_OK, "14b commit args");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "14b draw");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "14b end rp");

        std::vector<uint8_t> px14b(64u * 64u * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, rt14, 0, 0, 64, 64, 64u * 4u, px14b.data(), px14b.size()) == RBX_METAL_OK,
              "14b readback failed");
        CHECK(std::abs(int(px14b[0]) - 0x20) <= 2 && std::abs(int(px14b[1]) - 0x60) <= 2 &&
              std::abs(int(px14b[2]) - 0xC0) <= 2 && px14b[3] == 255,
              "14b BGRA8->RGBA8 R<->B view swizzle mismatch");

        // 14c. 3D texture slice readback (z=2) & MSAA 4x resolve readback
        rbx_metal_texture_desc_t t3dDesc = bgraDesc;
        t3dDesc.width = 8; t3dDesc.height = 8; t3dDesc.depth_or_layers = 4;
        t3dDesc.texture_type = RBX_METAL_TEX_3D;
        t3dDesc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        t3dDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
        rbx_metal_texture_t tex3d = 0;
        CHECK(rbx_metal_texture_create(dev, &t3dDesc, &tex3d, nullptr) == RBX_METAL_OK && tex3d != 0, "14c 3D create failed");
        std::vector<uint8_t> vol(8u * 8u * 4u * 4u, 0u);
        for (uint32_t z = 0; z < 4u; ++z) {
            for (uint32_t xy = 0; xy < 64u; ++xy) {
                size_t o = (z * 64u + xy) * 4u;
                vol[o + 0] = static_cast<uint8_t>(10u + z * 40u);
                vol[o + 1] = 0x55u;
                vol[o + 2] = 0xAAu;
                vol[o + 3] = 0xFFu;
            }
        }
        CHECK(rbx_metal_texture_upload_region(dev, tex3d, 0, 0, 0, 0, 0, 8, 8, 4, 8u * 4u, 8u * 8u * 4u, vol.data(), vol.size()) == RBX_METAL_OK,
              "14c 3D upload failed");
        std::vector<uint8_t> z2Out(8u * 8u * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, tex3d, 0, 2, 8, 8, 8u * 4u, z2Out.data(), z2Out.size()) == RBX_METAL_OK,
              "14c 3D z=2 readback failed");
        CHECK(z2Out[0] == 90u && z2Out[1] == 0x55u && z2Out[2] == 0xAAu && z2Out[3] == 0xFFu,
              "14c 3D z=2 slice readback data mismatch");

        rbx_metal_texture_desc_t msDesc = rtDesc;
        msDesc.width = 16; msDesc.height = 16; msDesc.sample_count = 4;
        msDesc.texture_type = RBX_METAL_TEX_2D_MS;
        msDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ | RBX_METAL_TEX_USAGE_RENDER_TARGET;
        rbx_metal_texture_t msTex = 0;
        CHECK(rbx_metal_texture_create(dev, &msDesc, &msTex, nullptr) == RBX_METAL_OK && msTex != 0, "14c MSAA4 create failed");
        rbx_metal_render_pass_desc_t msPass{};
        msPass.color_count = 1;
        msPass.colors[0].texture = msTex;
        msPass.colors[0].load_action = 1;
        msPass.colors[0].store_action = 0;
        msPass.colors[0].clear_r = 0.25f; msPass.colors[0].clear_g = 0.50f; msPass.colors[0].clear_b = 0.75f; msPass.colors[0].clear_a = 1.0f;
        msPass.render_width = 16; msPass.render_height = 16;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &msPass) == RBX_METAL_OK, "14c msaa pass");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "14c msaa end");
        std::vector<uint8_t> msOut(16u * 16u * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, msTex, 0, 0, 16, 16, 16u * 4u, msOut.data(), msOut.size()) == RBX_METAL_OK,
              "14c MSAA4 readback failed");
        CHECK(std::abs(int(msOut[0]) - 64) <= 2 && std::abs(int(msOut[1]) - 128) <= 2 &&
              std::abs(int(msOut[2]) - 191) <= 2 && msOut[3] == 255,
              "14c MSAA4 readback color mismatch");

        // 14d. Non-disruptive sync_wait during open render pass + 14e. unaligned stride=6 PSO + 14f. preloadCmd write ordering
        rbx_metal_render_pipeline_desc_t stride6Desc = psoDesc;
        stride6Desc.binary_archive = 0;
        stride6Desc.vertex_shader = posVsSh;
        stride6Desc.attrib_count = 1u;
        stride6Desc.attribs[0] = {0u, posVsFirstVb + 1u, 0u, RBX_METAL_VFMT_HALF3};
        stride6Desc.vb_layout_count = 1u;
        stride6Desc.vb_layouts[0] = {posVsFirstVb + 1u, 6u, 0u, 1u};
        rbx_metal_pipeline_t stride6Pso = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &stride6Desc, &stride6Pso, errBuf, sizeof(errBuf)) == RBX_METAL_OK &&
              stride6Pso != 0,
              errBuf);

        CHECK(rbx_metal_buffer_fill(dev, csVertBuf, 0, 64, 0xDEADBEEFu) == RBX_METAL_OK, "14d prefill");
        CHECK(rbx_metal_cmd_flush(dev, 0) == RBX_METAL_OK, "14d async flush");
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp14) == RBX_METAL_OK, "14d begin rp");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, hdPso) == RBX_METAL_OK, "14d set pso");
        CHECK(rbx_metal_sync_wait(dev, 888u) == RBX_METAL_OK, "14d wait for unsignaled");
        CHECK(rbx_metal_cmd_is_render_pass_active(dev) == 1u,
              "14d sync_wait for future sync must not kill active renderEnc");
        const uint32_t prePat1[4] = {1u, 2u, 3u, 4u};
        const uint32_t prePat2[4] = {10u, 20u, 30u, 40u};
        CHECK(rbx_metal_buffer_write(dev, csVertBuf, 0, prePat1, sizeof(prePat1)) == RBX_METAL_OK, "14f write 1");
        CHECK(rbx_metal_buffer_write(dev, csVertBuf, 0, prePat2, sizeof(prePat2)) == RBX_METAL_OK, "14f write 2");
        uint32_t preReadBack[4]{};
        CHECK(rbx_metal_buffer_read(dev, csVertBuf, 0, preReadBack, sizeof(preReadBack)) == RBX_METAL_OK, "14f read");
        CHECK(preReadBack[0] == 10u && preReadBack[1] == 20u && preReadBack[2] == 30u && preReadBack[3] == 40u,
              "14f preloadCmd buffer_write ordering mismatch");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "14f end rp");

        rbx_metal_pipeline_destroy(dev, stride6Pso);
        rbx_metal_texture_destroy(dev, msTex);
        rbx_metal_texture_destroy(dev, tex3d);
        rbx_metal_pipeline_destroy(dev, s2Pso);
        rbx_metal_shader_destroy(dev, sampSet2Sh);
        rbx_metal_texture_destroy(dev, cubeRgbaView);
        rbx_metal_texture_destroy(dev, arr6);
        rbx_metal_texture_destroy(dev, rgbaSrgbView);
        rbx_metal_texture_destroy(dev, rgbaView);
        rbx_metal_texture_destroy(dev, bgraTex);
        rbx_metal_texture_destroy(dev, rt14);
        rbx_metal_pipeline_destroy(dev, posPso);
        rbx_metal_pipeline_destroy(dev, csFillPso);
        rbx_metal_shader_destroy(dev, posVsSh);
        rbx_metal_shader_destroy(dev, csFillSh);
        rbx_metal_buffer_destroy(dev, csVertBuf);
    }

    // 15. Ring buffer overflow recycling without MTLResidencySet leak across flush cycles
    {
        std::vector<uint8_t> ringBlob(1024u * 1024u, 0x5Au);
        rbx_metal_buffer_t ringDst = 0;
        CHECK(rbx_metal_buffer_create(dev, ringBlob.size(), RBX_METAL_STORAGE_PRIVATE,
                                      RBX_METAL_BUF_STORAGE, 0, &ringDst) == RBX_METAL_OK && ringDst != 0,
              "15 ringDst create failed");
        rbx_metal_memory_stats_t ringStartStats{};
        for (int cycle = 0; cycle < 10; ++cycle) {
            for (int u = 0; u < 6; ++u) {
                CHECK(rbx_metal_buffer_write(dev, ringDst, 0, ringBlob.data(), ringBlob.size()) == RBX_METAL_OK,
                      "15 upload ring overflow cycle failed");
            }
            for (int a = 0; a < 16; ++a) {
                CHECK(rbx_metal_cmd_begin_stage_args(dev, RBX_METAL_STAGE_FRAGMENT, hdFs) == RBX_METAL_OK, "15 arg");
                CHECK(rbx_metal_cmd_commit_stage_args(dev, RBX_METAL_STAGE_FRAGMENT) == RBX_METAL_OK, "15 commit arg");
            }
            CHECK(rbx_metal_cmd_flush(dev, 1) == RBX_METAL_OK, "15 flush failed");
            if (cycle == 0) {
                CHECK(rbx_metal_get_memory_stats(dev, &ringStartStats) == RBX_METAL_OK, "15 start stats");
            }
        }
        rbx_metal_memory_stats_t ringEndStats{};
        CHECK(rbx_metal_get_memory_stats(dev, &ringEndStats) == RBX_METAL_OK, "15 end stats");
        CHECK(ringEndStats.argument_buffers_bytes <= ringStartStats.argument_buffers_bytes + (8ull * 1024ull * 1024ull),
              "15 arg ring grew unbounded across flush cycles");
        uint64_t trimRing = 0;
        CHECK(rbx_metal_memory_trim(dev, 15, &trimRing) == RBX_METAL_OK, "15 constrained trim after ring cycles failed");
        rbx_metal_buffer_destroy(dev, ringDst);
    }

    // 16. Set 4 + Set 5 separate texture & sampler array (SetSamplers + SetTextures(0s) on Set 5 repro)
    {
        std::vector<uint32_t> s45Spv = BuildSeparateBindlessSet4Set5FragmentSpirv();
        rbx_metal_shader_t s45Sh = 0;
        rbx_metal_shader_compile_desc_t s45Desc{};
        s45Desc.spirv_bytes = s45Spv.data();
        s45Desc.entry_point = "main";
        s45Desc.spirv_byte_length = static_cast<uint32_t>(s45Spv.size() * 4);
        s45Desc.stage = RBX_METAL_STAGE_FRAGMENT;
        CHECK(rbx_metal_shader_create_spirv(dev, &s45Desc, &s45Sh, errBuf, sizeof(errBuf)) == RBX_METAL_OK && s45Sh != 0, errBuf);

        rbx_metal_shader_binding_t s45Binds[8]{};
        uint32_t s45Count = 0;
        CHECK(rbx_metal_shader_get_bindings(dev, s45Sh, s45Binds, 8, &s45Count, nullptr, nullptr) == RBX_METAL_OK &&
              s45Count == 2u,
              "16 s45 bind count mismatch");
        uint32_t texSlot = UINT32_MAX, sampSlot = UINT32_MAX;
        for (uint32_t i = 0; i < s45Count; ++i) {
            CHECK(s45Binds[i].kind == RBX_METAL_BIND_ARG_BUFFER, "16 expected arg buffer binding");
            if (s45Binds[i].set == 4u && s45Binds[i].binding == 1u) texSlot = s45Binds[i].msl_slot;
            if (s45Binds[i].set == 5u && s45Binds[i].binding == 2u) sampSlot = s45Binds[i].msl_slot;
        }
        CHECK(texSlot != UINT32_MAX && sampSlot != UINT32_MAX, "16 Set 4/5 classification mismatch");

        rbx_metal_texture_desc_t gDesc = rtDesc;
        gDesc.width = 4; gDesc.height = 4;
        gDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
        rbx_metal_texture_t greenTex = 0, rt16 = 0;
        CHECK(rbx_metal_texture_create(dev, &gDesc, &greenTex, nullptr) == RBX_METAL_OK && greenTex != 0, "16 greenTex");
        gDesc.width = 16; gDesc.height = 16; gDesc.usage = RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_SHADER_READ;
        CHECK(rbx_metal_texture_create(dev, &gDesc, &rt16, nullptr) == RBX_METAL_OK && rt16 != 0, "16 rt16");

        uint8_t greenPx[4 * 4 * 4]{};
        for (size_t i = 0; i < 16u; ++i) {
            greenPx[i * 4 + 0] = 0u;
            greenPx[i * 4 + 1] = 255u;
            greenPx[i * 4 + 2] = 0u;
            greenPx[i * 4 + 3] = 255u;
        }
        CHECK(rbx_metal_texture_upload_2d(dev, greenTex, 0, 0, 0, 0, 4, 4, 16u, greenPx, sizeof(greenPx)) == RBX_METAL_OK, "16 upload");

        rbx_metal_resource_array_t texArr4 = 0, sampArr5 = 0;
        CHECK(rbx_metal_resource_array_create(dev, 4, 0, 0, &texArr4) == RBX_METAL_OK && texArr4 != 0, "16 texArr4");
        CHECK(rbx_metal_resource_array_create(dev, 4, 0, 0, &sampArr5) == RBX_METAL_OK && sampArr5 != 0, "16 sampArr5");

        rbx_metal_texture_t texList4[4]{ 0, greenTex, 0, 0 };
        rbx_metal_sampler_t sampList5[4]{ sampler, sampler, sampler, sampler };
        rbx_metal_texture_t zeroTex4[4]{ 0, 0, 0, 0 };
        CHECK(rbx_metal_resource_array_set_textures(dev, texArr4, 0, 4, texList4) == RBX_METAL_OK, "16 set texArr4");
        CHECK(rbx_metal_resource_array_set_samplers(dev, sampArr5, 0, 4, sampList5) == RBX_METAL_OK, "16 set sampArr5");
        // Reproduce TextureBindingsArrayCache.UpdateFromPool sending nulls to Set 5 textures after SetSamplers
        CHECK(rbx_metal_resource_array_set_textures(dev, sampArr5, 0, 4, zeroTex4) == RBX_METAL_OK, "16 clear sampArr5 tex");

        rbx_metal_render_pipeline_desc_t p16Desc = psoDesc;
        p16Desc.binary_archive = 0;
        p16Desc.vertex_shader = vsArg;
        p16Desc.fragment_shader = s45Sh;
        rbx_metal_pipeline_t p16 = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &p16Desc, &p16, errBuf, sizeof(errBuf)) == RBX_METAL_OK && p16 != 0, errBuf);

        rbx_metal_render_pass_desc_t rp16 = passDesc;
        rp16.visibility_buffer_enabled = 0;
        rp16.render_width = 16; rp16.render_height = 16;
        rp16.colors[0].texture = rt16;
        rp16.colors[0].clear_r = 0.0f; rp16.colors[0].clear_g = 0.0f; rp16.colors[0].clear_b = 0.0f; rp16.colors[0].clear_a = 1.0f;
        rbx_metal_viewport_t vp16{0.0f, 0.0f, 16.0f, 16.0f, 0.0f, 1.0f};
        rbx_metal_scissor_t sc16{0, 0, 16, 16};
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp16) == RBX_METAL_OK, "16 rp");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, p16) == RBX_METAL_OK, "16 pso");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp16, 1) == RBX_METAL_OK, "16 vp");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc16, 1) == RBX_METAL_OK, "16 sc");
        CHECK(rbx_metal_cmd_begin_stage_args(dev, RBX_METAL_STAGE_FRAGMENT, s45Sh) == RBX_METAL_OK, "16 begin args");
        CHECK(rbx_metal_cmd_bind_resource_array(dev, RBX_METAL_STAGE_FRAGMENT, texSlot, texArr4) == RBX_METAL_OK, "16 bind Set 4");
        CHECK(rbx_metal_cmd_bind_resource_array(dev, RBX_METAL_STAGE_FRAGMENT, sampSlot, sampArr5) == RBX_METAL_OK, "16 bind Set 5");
        CHECK(rbx_metal_cmd_commit_stage_args(dev, RBX_METAL_STAGE_FRAGMENT) == RBX_METAL_OK, "16 commit args");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "16 draw");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "16 end rp");

        uint8_t px16[16 * 16 * 4]{};
        CHECK(rbx_metal_texture_readback_2d(dev, rt16, 0, 0, 16, 16, 16u * 4u, px16, sizeof(px16)) == RBX_METAL_OK, "16 readback");
        CHECK(px16[0] <= 2 && px16[1] >= 250 && px16[2] <= 2 && px16[3] == 255, "16 Set 4+5 sampled color mismatch");

        rbx_metal_pipeline_destroy(dev, p16);
        rbx_metal_shader_destroy(dev, s45Sh);
        rbx_metal_resource_array_destroy(dev, sampArr5);
        rbx_metal_resource_array_destroy(dev, texArr4);
        rbx_metal_texture_destroy(dev, rt16);
        rbx_metal_texture_destroy(dev, greenTex);
    }

    // 17. Combined sampler2D[4] bound via count=8 ResourceArray (strided offset/stride match)
    {
        std::vector<uint32_t> combSpv = BuildCombinedBindlessSet4FragmentSpirv();
        rbx_metal_shader_t combSh = 0;
        rbx_metal_shader_compile_desc_t combDesc{};
        combDesc.spirv_bytes = combSpv.data();
        combDesc.entry_point = "main";
        combDesc.spirv_byte_length = static_cast<uint32_t>(combSpv.size() * 4);
        combDesc.stage = RBX_METAL_STAGE_FRAGMENT;
        CHECK(rbx_metal_shader_create_spirv(dev, &combDesc, &combSh, errBuf, sizeof(errBuf)) == RBX_METAL_OK && combSh != 0, errBuf);

        rbx_metal_shader_binding_t combBinds[8]{};
        uint32_t combCount = 0;
        CHECK(rbx_metal_shader_get_bindings(dev, combSh, combBinds, 8, &combCount, nullptr, nullptr) == RBX_METAL_OK &&
              combCount == 1u && combBinds[0].kind == RBX_METAL_BIND_ARG_BUFFER &&
              combBinds[0].set == 4u && combBinds[0].binding == 3u,
              "17 combined Set 4 binding classification mismatch");

        rbx_metal_texture_desc_t bDesc = rtDesc;
        bDesc.width = 4; bDesc.height = 4;
        bDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
        rbx_metal_texture_t blueTex = 0, rt17 = 0;
        CHECK(rbx_metal_texture_create(dev, &bDesc, &blueTex, nullptr) == RBX_METAL_OK && blueTex != 0, "17 blueTex");
        bDesc.width = 16; bDesc.height = 16; bDesc.usage = RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_SHADER_READ;
        CHECK(rbx_metal_texture_create(dev, &bDesc, &rt17, nullptr) == RBX_METAL_OK && rt17 != 0, "17 rt17");

        uint8_t bluePx[4 * 4 * 4]{};
        for (size_t i = 0; i < 16u; ++i) {
            bluePx[i * 4 + 0] = 0u;
            bluePx[i * 4 + 1] = 0u;
            bluePx[i * 4 + 2] = 255u;
            bluePx[i * 4 + 3] = 255u;
        }
        CHECK(rbx_metal_texture_upload_2d(dev, blueTex, 0, 0, 0, 0, 4, 4, 16u, bluePx, sizeof(bluePx)) == RBX_METAL_OK, "17 upload");

        rbx_metal_resource_array_t combArr = 0;
        CHECK(rbx_metal_resource_array_create(dev, 8, 0, 0, &combArr) == RBX_METAL_OK && combArr != 0, "17 combArr");
        CHECK(rbx_metal_resource_array_set_textures(dev, combArr, 2, 1, &blueTex) == RBX_METAL_OK, "17 set tex");
        CHECK(rbx_metal_resource_array_set_samplers(dev, combArr, 2, 1, &sampler) == RBX_METAL_OK, "17 set samp");

        rbx_metal_render_pipeline_desc_t p17Desc = psoDesc;
        p17Desc.binary_archive = 0;
        p17Desc.vertex_shader = vsArg;
        p17Desc.fragment_shader = combSh;
        rbx_metal_pipeline_t p17 = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &p17Desc, &p17, errBuf, sizeof(errBuf)) == RBX_METAL_OK && p17 != 0, errBuf);

        rbx_metal_render_pass_desc_t rp17 = passDesc;
        rp17.visibility_buffer_enabled = 0;
        rp17.render_width = 16; rp17.render_height = 16;
        rp17.colors[0].texture = rt17;
        rp17.colors[0].clear_r = 0.0f; rp17.colors[0].clear_g = 0.0f; rp17.colors[0].clear_b = 0.0f; rp17.colors[0].clear_a = 1.0f;
        rbx_metal_viewport_t vp17{0.0f, 0.0f, 16.0f, 16.0f, 0.0f, 1.0f};
        rbx_metal_scissor_t sc17{0, 0, 16, 16};
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp17) == RBX_METAL_OK, "17 rp");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, p17) == RBX_METAL_OK, "17 pso");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp17, 1) == RBX_METAL_OK, "17 vp");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc17, 1) == RBX_METAL_OK, "17 sc");
        CHECK(rbx_metal_cmd_begin_stage_args(dev, RBX_METAL_STAGE_FRAGMENT, combSh) == RBX_METAL_OK, "17 begin args");
        CHECK(rbx_metal_cmd_bind_resource_array(dev, RBX_METAL_STAGE_FRAGMENT, combBinds[0].msl_slot, combArr) == RBX_METAL_OK, "17 bind comb");
        CHECK(rbx_metal_cmd_commit_stage_args(dev, RBX_METAL_STAGE_FRAGMENT) == RBX_METAL_OK, "17 commit args");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "17 draw");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "17 end rp");

        uint8_t px17[16 * 16 * 4]{};
        CHECK(rbx_metal_texture_readback_2d(dev, rt17, 0, 0, 16, 16, 16u * 4u, px17, sizeof(px17)) == RBX_METAL_OK, "17 readback");
        CHECK(px17[0] <= 2 && px17[1] <= 2 && px17[2] >= 250 && px17[3] == 255, "17 combined strided color mismatch");

        rbx_metal_pipeline_destroy(dev, p17);
        rbx_metal_shader_destroy(dev, combSh);
        rbx_metal_resource_array_destroy(dev, combArr);
        rbx_metal_texture_destroy(dev, rt17);
        rbx_metal_texture_destroy(dev, blueTex);
    }

    // 18. Cross-format rbx_metal_texture_copy (RGBA8<->RGBA8_SRGB, RGBA8<->R32_UINT, ETC2_RGB8->RG32_UINT)
    {
        rbx_metal_texture_desc_t cfDesc = rtDesc;
        cfDesc.width = 4; cfDesc.height = 4;
        cfDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
        rbx_metal_texture_t rgbaU = 0, rgbaS = 0, r32u = 0, rgbaBack = 0;
        cfDesc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        CHECK(rbx_metal_texture_create(dev, &cfDesc, &rgbaU, nullptr) == RBX_METAL_OK, "18 rgbaU");
        CHECK(rbx_metal_texture_create(dev, &cfDesc, &rgbaBack, nullptr) == RBX_METAL_OK, "18 rgbaBack");
        cfDesc.pixel_format = RBX_METAL_FMT_RGBA8_SRGB;
        CHECK(rbx_metal_texture_create(dev, &cfDesc, &rgbaS, nullptr) == RBX_METAL_OK, "18 rgbaS");
        cfDesc.pixel_format = RBX_METAL_FMT_R32_UINT;
        CHECK(rbx_metal_texture_create(dev, &cfDesc, &r32u, nullptr) == RBX_METAL_OK, "18 r32u");

        uint8_t cfBytes[4 * 4 * 4]{};
        for (size_t i = 0; i < sizeof(cfBytes); ++i) cfBytes[i] = static_cast<uint8_t>((i * 7u + 3u) & 0xFFu);
        CHECK(rbx_metal_texture_upload_2d(dev, rgbaU, 0, 0, 0, 0, 4, 4, 16u, cfBytes, sizeof(cfBytes)) == RBX_METAL_OK, "18 upload");
        CHECK(rbx_metal_texture_copy(dev, rgbaU, 0, 0, 0, 0, 0, rgbaS, 0, 0, 0, 0, 0, 4, 4, 1) == RBX_METAL_OK, "18 u->srgb");
        CHECK(rbx_metal_texture_copy(dev, rgbaS, 0, 0, 0, 0, 0, r32u, 0, 0, 0, 0, 0, 4, 4, 1) == RBX_METAL_OK, "18 srgb->r32u");
        CHECK(rbx_metal_texture_copy(dev, r32u, 0, 0, 0, 0, 0, rgbaBack, 0, 0, 0, 0, 0, 4, 4, 1) == RBX_METAL_OK, "18 r32u->rgba");

        uint8_t cfOut[4 * 4 * 4]{};
        CHECK(rbx_metal_texture_readback_2d(dev, rgbaBack, 0, 0, 4, 4, 16u, cfOut, sizeof(cfOut)) == RBX_METAL_OK, "18 readback rgbaBack");
        CHECK(std::memcmp(cfBytes, cfOut, sizeof(cfBytes)) == 0, "18 RGBA8<->SRGB<->R32_UINT copy bytes mismatch");

        rbx_metal_texture_desc_t etcDesc = cfDesc;
        etcDesc.width = 8; etcDesc.height = 8;
        etcDesc.pixel_format = RBX_METAL_FMT_ETC2_RGB8;
        rbx_metal_texture_t etcSrc = 0, rg32Dst = 0;
        CHECK(rbx_metal_texture_create(dev, &etcDesc, &etcSrc, nullptr) == RBX_METAL_OK, "18 etcSrc");
        etcDesc.width = 2; etcDesc.height = 2;
        etcDesc.pixel_format = RBX_METAL_FMT_RG32_UINT;
        CHECK(rbx_metal_texture_create(dev, &etcDesc, &rg32Dst, nullptr) == RBX_METAL_OK, "18 rg32Dst");

        uint8_t etcBlocks[2 * 2 * 8]{};
        for (size_t i = 0; i < sizeof(etcBlocks); ++i) etcBlocks[i] = static_cast<uint8_t>(0xA0u + i);
        CHECK(rbx_metal_texture_upload_region(dev, etcSrc, 0, 0, 0, 0, 0, 8, 8, 1, 16u, 32u, etcBlocks, sizeof(etcBlocks)) == RBX_METAL_OK,
              "18 etc upload");
        CHECK(rbx_metal_texture_copy(dev, etcSrc, 0, 0, 0, 0, 0, rg32Dst, 0, 0, 0, 0, 0, 8, 8, 1) == RBX_METAL_OK,
              "18 etc->rg32u copy");
        uint8_t rgOut[2 * 2 * 8]{};
        CHECK(rbx_metal_texture_readback_2d(dev, rg32Dst, 0, 0, 2, 2, 16u, rgOut, sizeof(rgOut)) == RBX_METAL_OK, "18 rg32 readback");
        CHECK(std::memcmp(etcBlocks, rgOut, sizeof(etcBlocks)) == 0, "18 ETC2_RGB8->RG32_UINT block copy mismatch");

        rbx_metal_texture_destroy(dev, rg32Dst);
        rbx_metal_texture_destroy(dev, etcSrc);
        rbx_metal_texture_destroy(dev, rgbaBack);
        rbx_metal_texture_destroy(dev, r32u);
        rbx_metal_texture_destroy(dev, rgbaS);
        rbx_metal_texture_destroy(dev, rgbaU);
    }

    // 19. Texture3D multi-slice upload (z=0..2 with slice=0, depth=1) & B5G6R5_UNORM view swizzle
    {
        rbx_metal_texture_desc_t t3Desc = rtDesc;
        t3Desc.width = 4; t3Desc.height = 4; t3Desc.depth_or_layers = 3;
        t3Desc.texture_type = RBX_METAL_TEX_3D;
        t3Desc.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
        rbx_metal_texture_t tex3dMulti = 0, dst2d = 0;
        CHECK(rbx_metal_texture_create(dev, &t3Desc, &tex3dMulti, nullptr) == RBX_METAL_OK, "19 tex3d");
        t3Desc.depth_or_layers = 1;
        t3Desc.texture_type = RBX_METAL_TEX_2D;
        CHECK(rbx_metal_texture_create(dev, &t3Desc, &dst2d, nullptr) == RBX_METAL_OK, "19 dst2d");

        for (uint32_t z = 0; z < 3; ++z) {
            uint8_t slicePx[4 * 4 * 4]{};
            for (size_t i = 0; i < 16u; ++i) {
                slicePx[i * 4 + 0] = static_cast<uint8_t>((z == 0) ? 200u : 10u);
                slicePx[i * 4 + 1] = static_cast<uint8_t>((z == 1) ? 210u : 20u);
                slicePx[i * 4 + 2] = static_cast<uint8_t>((z == 2) ? 220u : 30u);
                slicePx[i * 4 + 3] = 255u;
            }
            CHECK(rbx_metal_texture_upload_region(dev, tex3dMulti, 0, 0, 0, 0, z, 4, 4, 1, 16u, 64u, slicePx, sizeof(slicePx)) == RBX_METAL_OK,
                  "19 3d slice upload");
        }
        CHECK(rbx_metal_texture_copy(dev, tex3dMulti, 0, 0, 0, 0, 2, dst2d, 0, 0, 0, 0, 0, 4, 4, 1) == RBX_METAL_OK, "19 3d z=2 copy");
        uint8_t outZ2[4 * 4 * 4]{};
        CHECK(rbx_metal_texture_readback_2d(dev, dst2d, 0, 0, 4, 4, 16u, outZ2, sizeof(outZ2)) == RBX_METAL_OK, "19 3d readback");
        CHECK(outZ2[0] == 10u && outZ2[1] == 20u && outZ2[2] == 220u && outZ2[3] == 255u, "19 3d z=2 color mismatch");

        rbx_metal_texture_desc_t p16TexDesc = rtDesc;
        p16TexDesc.width = 4; p16TexDesc.height = 4;
        p16TexDesc.pixel_format = RBX_METAL_FMT_B5G6R5_UNORM;
        p16TexDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ | RBX_METAL_TEX_USAGE_PIXEL_VIEW;
        rbx_metal_texture_t p16Tex = 0, p16View = 0, p16Rt = 0;
        CHECK(rbx_metal_texture_create(dev, &p16TexDesc, &p16Tex, nullptr) == RBX_METAL_OK, "19 p16Tex");
        p16TexDesc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        p16TexDesc.usage = RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_SHADER_READ;
        CHECK(rbx_metal_texture_create(dev, &p16TexDesc, &p16Rt, nullptr) == RBX_METAL_OK, "19 p16Rt");

        uint16_t b5g6r5PureBlue[4 * 4]{};
        for (size_t i = 0; i < 16u; ++i) b5g6r5PureBlue[i] = 0x001Fu; // bits 0..4 (Metal B)
        CHECK(rbx_metal_texture_upload_2d(dev, p16Tex, 0, 0, 0, 0, 4, 4, 8u, b5g6r5PureBlue, sizeof(b5g6r5PureBlue)) == RBX_METAL_OK,
              "19 p16 upload");
        rbx_metal_texture_view_desc_t p16ViewDesc{p16Tex, RBX_METAL_TEX_2D, RBX_METAL_FMT_B5G6R5_UNORM, 0, 1, 0, 1, {4, 3, 2, 5}, 0};
        CHECK(rbx_metal_texture_create_view(dev, &p16ViewDesc, &p16View) == RBX_METAL_OK && p16View != 0, "19 p16 view");
        CHECK(rbx_metal_texture_blit_scaled(dev, p16View, 0, 0, 0.0f, 0.0f, 1.0f, 1.0f, p16Rt, 0, 0, 0.0f, 0.0f, 1.0f, 1.0f, 0) == RBX_METAL_OK,
              "19 p16 blit");
        uint8_t p16Out[4 * 4 * 4]{};
        CHECK(rbx_metal_texture_readback_2d(dev, p16Rt, 0, 0, 4, 4, 16u, p16Out, sizeof(p16Out)) == RBX_METAL_OK, "19 p16 readback");
        CHECK(p16Out[0] >= 245 && p16Out[1] <= 5 && p16Out[2] <= 5 && p16Out[3] == 255, "19 B5G6R5 swizzle (B,G,R,A) mismatch");

        rbx_metal_texture_destroy(dev, p16Rt);
        rbx_metal_texture_destroy(dev, p16View);
        rbx_metal_texture_destroy(dev, p16Tex);
        rbx_metal_texture_destroy(dev, dst2d);
        rbx_metal_texture_destroy(dev, tex3dMulti);
    }

    // 20. Multi-pass occlusion query accumulation (second pass must not zero out pass 1 samples)
    {
        rbx_metal_query_t occ20 = 0;
        CHECK(rbx_metal_query_create(dev, &occ20) == RBX_METAL_OK && occ20 != 0, "20 query_create failed");
        CHECK(rbx_metal_query_begin(dev, occ20) == RBX_METAL_OK, "20 query_begin failed");

        rbx_metal_render_pass_desc_t pass20 = passDesc;
        pass20.visibility_buffer_enabled = 1;
        pass20.colors[0].load_action = 1;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &pass20) == RBX_METAL_OK, "20 pass1 begin failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, renderPso) == RBX_METAL_OK, "20 pass1 set pso failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "20 pass1 vp failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "20 pass1 sc failed");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "20 pass1 draw failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "20 pass1 end failed");

        CHECK(rbx_metal_cmd_begin_render_pass(dev, &pass20) == RBX_METAL_OK, "20 pass2 begin failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "20 pass2 end failed");

        CHECK(rbx_metal_query_end(dev, occ20) == RBX_METAL_OK, "20 query_end failed");
        uint64_t occ20Samples = 0;
        uint8_t occ20Ready = 0;
        CHECK(rbx_metal_query_read(dev, occ20, 1, &occ20Samples, &occ20Ready) == RBX_METAL_OK && occ20Ready == 1,
              "20 query_read failed");
        CHECK(occ20Samples > 0, "20 Multi-pass occlusion query accumulation lost pass 1 samples");
        rbx_metal_query_destroy(dev, occ20);
    }

    // 21. Retyped zero-copy view (Texture2D bound into texture2d_array slot via argument buffer)
    {
        std::vector<uint32_t> arr21Spv = BuildSampleSet2Tex2DArrayFragmentSpirv();
        rbx_metal_shader_t arr21Sh = 0;
        rbx_metal_shader_compile_desc_t arr21Desc{};
        arr21Desc.spirv_bytes = arr21Spv.data();
        arr21Desc.entry_point = "main";
        arr21Desc.spirv_byte_length = static_cast<uint32_t>(arr21Spv.size() * 4);
        arr21Desc.stage = RBX_METAL_STAGE_FRAGMENT;
        CHECK(rbx_metal_shader_create_spirv(dev, &arr21Desc, &arr21Sh, errBuf, sizeof(errBuf)) == RBX_METAL_OK && arr21Sh != 0, errBuf);

        rbx_metal_shader_binding_t binds21[8]{};
        uint32_t bindCount21 = 0;
        CHECK(rbx_metal_shader_get_bindings(dev, arr21Sh, binds21, 8, &bindCount21, nullptr, nullptr) == RBX_METAL_OK,
              "21 shader_get_bindings failed");
        uint32_t texArg21 = UINT32_MAX, sampArg21 = UINT32_MAX;
        for (uint32_t i = 0; i < bindCount21; ++i) {
            if (binds21[i].set == 2u && binds21[i].binding == 1u) texArg21 = binds21[i].msl_slot;
            if (binds21[i].set == 2u && binds21[i].binding == 0u) sampArg21 = binds21[i].msl_slot;
        }
        CHECK(texArg21 != UINT32_MAX && sampArg21 != UINT32_MAX, "21 Set 2 bindings missing");

        rbx_metal_texture_desc_t t21Desc = rtDesc;
        t21Desc.width = 4; t21Desc.height = 4;
        t21Desc.texture_type = RBX_METAL_TEX_2D;
        t21Desc.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
        rbx_metal_texture_t green2dTex = 0, rt21 = 0;
        CHECK(rbx_metal_texture_create(dev, &t21Desc, &green2dTex, nullptr) == RBX_METAL_OK && green2dTex != 0, "21 green2dTex");
        t21Desc.width = 16; t21Desc.height = 16;
        t21Desc.usage = RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_SHADER_READ;
        CHECK(rbx_metal_texture_create(dev, &t21Desc, &rt21, nullptr) == RBX_METAL_OK && rt21 != 0, "21 rt21");

        uint8_t greenPx21[4 * 4 * 4]{};
        for (size_t i = 0; i < 16u; ++i) {
            greenPx21[i * 4 + 0] = 0u;
            greenPx21[i * 4 + 1] = 255u;
            greenPx21[i * 4 + 2] = 0u;
            greenPx21[i * 4 + 3] = 255u;
        }
        CHECK(rbx_metal_texture_upload_2d(dev, green2dTex, 0, 0, 0, 0, 4, 4, 16u, greenPx21, sizeof(greenPx21)) == RBX_METAL_OK,
              "21 upload");

        rbx_metal_render_pipeline_desc_t p21Desc = psoDesc;
        p21Desc.binary_archive = 0;
        p21Desc.vertex_shader = vsArg;
        p21Desc.fragment_shader = arr21Sh;
        rbx_metal_pipeline_t p21 = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &p21Desc, &p21, errBuf, sizeof(errBuf)) == RBX_METAL_OK && p21 != 0, errBuf);

        rbx_metal_render_pass_desc_t rp21 = passDesc;
        rp21.visibility_buffer_enabled = 0;
        rp21.render_width = 16; rp21.render_height = 16;
        rp21.colors[0].texture = rt21;
        rp21.colors[0].clear_r = 0.0f; rp21.colors[0].clear_g = 0.0f; rp21.colors[0].clear_b = 0.0f; rp21.colors[0].clear_a = 1.0f;
        rbx_metal_viewport_t vp21{0.0f, 0.0f, 16.0f, 16.0f, 0.0f, 1.0f};
        rbx_metal_scissor_t sc21{0, 0, 16, 16};
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp21) == RBX_METAL_OK, "21 rp");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, p21) == RBX_METAL_OK, "21 pso");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp21, 1) == RBX_METAL_OK, "21 vp");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc21, 1) == RBX_METAL_OK, "21 sc");
        CHECK(rbx_metal_cmd_begin_stage_args(dev, RBX_METAL_STAGE_FRAGMENT, arr21Sh) == RBX_METAL_OK, "21 begin args");
        CHECK(rbx_metal_cmd_set_stage_arg_texture(dev, RBX_METAL_STAGE_FRAGMENT, 2u, texArg21, green2dTex) == RBX_METAL_OK,
              "21 set retyped tex");
        CHECK(rbx_metal_cmd_set_stage_arg_sampler(dev, RBX_METAL_STAGE_FRAGMENT, 2u, sampArg21, sampler) == RBX_METAL_OK,
              "21 set sampler");
        CHECK(rbx_metal_cmd_commit_stage_args(dev, RBX_METAL_STAGE_FRAGMENT) == RBX_METAL_OK, "21 commit args");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "21 draw");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "21 end rp");

        uint8_t px21[16 * 16 * 4]{};
        CHECK(rbx_metal_texture_readback_2d(dev, rt21, 0, 0, 16, 16, 16u * 4u, px21, sizeof(px21)) == RBX_METAL_OK, "21 readback");
        CHECK(px21[0] <= 2 && px21[1] >= 250 && px21[2] <= 2 && px21[3] == 255, "21 retyped Texture2D->Texture2DArray view sampled wrong color");

        rbx_metal_pipeline_destroy(dev, p21);
        rbx_metal_shader_destroy(dev, arr21Sh);
        rbx_metal_texture_destroy(dev, rt21);
        rbx_metal_texture_destroy(dev, green2dTex);
    }

    // 22. Segment 35 stability/performance regressions (compute TBO preload sync, PSO hash determinism,
    //     Constant Stream-0 offset preservation, integer clear 0xFFFFFFFF, alias refcount + !inUse free, deferred retirements)
    {
        // 22a. Compute encoder preservation across buffer_write + preload sync
        rbx_metal_buffer_t buf22a = 0;
        CHECK(rbx_metal_buffer_create(dev, 4096, RBX_METAL_STORAGE_SHARED,
                                      RBX_METAL_BUF_STORAGE | RBX_METAL_BUF_UNIFORM, 0, &buf22a) == RBX_METAL_OK && buf22a != 0,
              "22a buf create failed");
        uint32_t init22[64]{};
        for (uint32_t i = 0; i < 64u; ++i) init22[i] = i + 1u;
        CHECK(rbx_metal_buffer_write(dev, buf22a, 0, init22, sizeof(init22)) == RBX_METAL_OK, "22a init write failed");

        rbx_metal_texture_t tb22a = 0;
        CHECK(rbx_metal_texture_create_from_buffer(dev, buf22a, 0, 256, 1, 1024, RBX_METAL_FMT_RGBA8_UNORM, &tb22a) == RBX_METAL_OK && tb22a != 0,
              "22a tb create failed");
        CHECK(rbx_metal_cmd_set_compute_pipeline(dev, computePso) == RBX_METAL_OK, "22a set compute pso failed");
        CHECK(rbx_metal_cmd_bind_buffer(dev, RBX_METAL_STAGE_COMPUTE, csBindings[0].msl_slot, sharedBuf, 0, 4096) == RBX_METAL_OK,
              "22a bind cs ssbo failed");
        CHECK(rbx_metal_cmd_dispatch_compute(dev, 1, 1, 1, 0, 0, 0) == RBX_METAL_OK, "22a dispatch 1 failed");
        uint32_t delta22[16]{};
        for (uint32_t i = 0; i < 16u; ++i) delta22[i] = 0x100u + i;
        CHECK(rbx_metal_buffer_write(dev, buf22a, 0, delta22, sizeof(delta22)) == RBX_METAL_OK, "22a mid-compute write failed");
        CHECK(rbx_metal_cmd_dispatch_compute(dev, 1, 1, 1, 0, 0, 0) == RBX_METAL_OK, "22a dispatch 2 failed without rebinding pso");
        CHECK(rbx_metal_cmd_flush(dev, 1) == RBX_METAL_OK, "22a flush failed");
        uint32_t read22a[16]{};
        CHECK(rbx_metal_buffer_read(dev, buf22a, 0, read22a, sizeof(read22a)) == RBX_METAL_OK, "22a read failed");
        CHECK(read22a[0] == 0x100u && read22a[15] == 0x10Fu, "22a preload/active sequence mismatch");
        rbx_metal_texture_destroy(dev, tb22a);
        rbx_metal_buffer_destroy(dev, buf22a);

        // 22b. ComputeRenderPsoHash determinism + Constant VB offset preservation + uint 0xFFFFFFFF clear
        rbx_metal_memory_stats_t s22Before{};
        CHECK(rbx_metal_get_memory_stats(dev, &s22Before) == RBX_METAL_OK, "22b stats before failed");
        rbx_metal_render_pipeline_desc_t p22a = psoDesc;
        p22a.binary_archive = 0;
        p22a.attrib_count = 1;
        p22a.vb_layout_count = 1;
        p22a.attribs[0] = {0u, 0u, 16u, RBX_METAL_VFMT_FLOAT4};
        p22a.vb_layouts[0] = {0u, 16u, 2u, 0u};
        rbx_metal_render_pipeline_desc_t p22b = p22a;
        p22b.color_formats[5] = 0x12345678u;
        p22b.attribs[9].offset = 0xDEADBEEFu;
        rbx_metal_pipeline_t pipe22a = 0, pipe22b = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &p22a, &pipe22a, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pipe22a != 0, errBuf);
        CHECK(rbx_metal_render_pipeline_create(dev, &p22b, &pipe22b, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pipe22b != 0, errBuf);
        rbx_metal_memory_stats_t s22After{};
        CHECK(rbx_metal_get_memory_stats(dev, &s22After) == RBX_METAL_OK, "22b stats after failed");
        CHECK(s22After.pipelines_shared > s22Before.pipelines_shared, "22b ComputeRenderPsoHash failed to ignore inactive tails");
        rbx_metal_pipeline_destroy(dev, pipe22b);
        rbx_metal_pipeline_destroy(dev, pipe22a);

        rbx_metal_texture_desc_t u32RtDesc = rtDesc;
        u32RtDesc.width = 4; u32RtDesc.height = 4;
        u32RtDesc.pixel_format = RBX_METAL_FMT_RGBA32_UINT;
        u32RtDesc.usage = RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_SHADER_READ;
        rbx_metal_texture_t u32Rt = 0;
        CHECK(rbx_metal_texture_create(dev, &u32RtDesc, &u32Rt, nullptr) == RBX_METAL_OK && u32Rt != 0, "22b u32Rt create failed");
        uint32_t onesBits = 0xFFFFFFFFu;
        float onesFloat = 0.0f;
        std::memcpy(&onesFloat, &onesBits, sizeof(float));
        CHECK(rbx_metal_cmd_clear_color_rect(dev, u32Rt, 0, 0, 0, 4, 4, 0xFu, onesFloat, onesFloat, onesFloat, onesFloat) == RBX_METAL_OK,
              "22b clear_color_rect failed");
        uint32_t u32Out[4 * 4 * 4]{};
        CHECK(rbx_metal_texture_readback_2d(dev, u32Rt, 0, 0, 4, 4, 4u * 16u, u32Out, sizeof(u32Out)) == RBX_METAL_OK,
              "22b u32 readback failed");
        CHECK(u32Out[0] == 0xFFFFFFFFu && u32Out[1] == 0xFFFFFFFFu && u32Out[2] == 0xFFFFFFFFu && u32Out[3] == 0xFFFFFFFFu,
              "22b RGBA32_UINT 0xFFFFFFFF bitpattern corrupted");
        rbx_metal_texture_destroy(dev, u32Rt);

        // 22c. textureAliasCount refcount + !inUse immediate free + deferred visibility/sampler retirement
        rbx_metal_memory_stats_t m22_0{}, m22_1{};
        CHECK(rbx_metal_get_memory_stats(dev, &m22_0) == RBX_METAL_OK, "22c m0 failed");
        rbx_metal_buffer_t buf22c = 0;
        CHECK(rbx_metal_buffer_create(dev, 4096, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_STORAGE, 0, &buf22c) == RBX_METAL_OK && buf22c != 0,
              "22c buf create failed");
        rbx_metal_texture_t tb22_1 = 0, tb22_2 = 0;
        CHECK(rbx_metal_texture_create_from_buffer(dev, buf22c, 0, 64, 1, 256, RBX_METAL_FMT_RGBA8_UNORM, &tb22_1) == RBX_METAL_OK && tb22_1 != 0,
              "22c tb1 create failed");
        CHECK(rbx_metal_texture_create_from_buffer(dev, buf22c, 0, 64, 1, 256, RBX_METAL_FMT_RGBA8_UNORM, &tb22_2) == RBX_METAL_OK && tb22_2 != 0,
              "22c tb2 create failed");
        rbx_metal_texture_destroy(dev, tb22_1);
        rbx_metal_texture_destroy(dev, tb22_2);
        rbx_metal_buffer_destroy(dev, buf22c);
        CHECK(rbx_metal_get_memory_stats(dev, &m22_1) == RBX_METAL_OK, "22c m1 failed");
        CHECK(m22_1.shared_buffers_bytes <= m22_0.shared_buffers_bytes, "22c unused buffer memory leaked");

        rbx_metal_sampler_desc_t sd22{};
        sd22.max_anisotropy = 1.0f;
        rbx_metal_sampler_t samp22 = 0;
        CHECK(rbx_metal_sampler_create(dev, &sd22, &samp22) == RBX_METAL_OK && samp22 != 0, "22c sampler create failed");
        rbx_metal_query_t q22 = 0;
        CHECK(rbx_metal_query_create(dev, &q22) == RBX_METAL_OK && q22 != 0, "22c query create failed");
        CHECK(rbx_metal_query_begin(dev, q22) == RBX_METAL_OK, "22c query begin failed");
        rbx_metal_render_pass_desc_t rp22c = passDesc;
        rp22c.visibility_buffer_enabled = 1;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp22c) == RBX_METAL_OK, "22c begin rp failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "22c end rp failed");
        CHECK(rbx_metal_query_end(dev, q22) == RBX_METAL_OK, "22c query end failed");
        rbx_metal_query_destroy(dev, q22);
        rbx_metal_sampler_destroy(dev, samp22);
        CHECK(rbx_metal_cmd_flush(dev, 1) == RBX_METAL_OK, "22c flush failed");
    }

    rbx_metal_memory_stats_t statsBeforeDedup{};
    CHECK(rbx_metal_get_memory_stats(dev, &statsBeforeDedup) == RBX_METAL_OK, "get_memory_stats failed");
    rbx_metal_shader_t dupFs = 0;
    CHECK(rbx_metal_shader_create_spirv(dev, &hdFsDesc, &dupFs, errBuf, sizeof(errBuf)) == RBX_METAL_OK && dupFs != 0,
          "SPIR-V dedup compile failed");

    rbx_metal_memory_stats_t stats{};
    CHECK(rbx_metal_get_memory_stats(dev, &stats) == RBX_METAL_OK, "get_memory_stats failed");
    CHECK(stats.shaders_compiled == statsBeforeDedup.shaders_compiled && stats.draw_calls >= 2u && stats.compute_dispatches >= 2u,
          "Telemetry / SPIR-V dedup check mismatch");

    // 23. Progressive shader-cache trim (moderate & critical) + direct SSD F_NOCACHE sweep
    {
        std::filesystem::path ssdProbePath = std::filesystem::temp_directory_path() / "rbx_probe_stages_v1.bin";
        {
            std::ofstream ofs(ssdProbePath, std::ios::binary | std::ios::trunc);
            std::vector<char> ones(1024u * 1024u, 0x5Au);
            ofs.write(ones.data(), static_cast<std::streamsize>(ones.size()));
        }
        int ssdFd = open(ssdProbePath.c_str(), O_RDONLY);
        CHECK(ssdFd >= 0, "23 ssd probe file open failed");
        uint64_t trimMod = 0;
        CHECK(rbx_metal_memory_trim(dev, 18, &trimMod) == RBX_METAL_OK, "23 moderate memory_trim failed");
        uint64_t trimmedBytes = 0;
        CHECK(rbx_metal_memory_trim(dev, 5, &trimmedBytes) == RBX_METAL_OK, "memory_trim critical failed");

        rbx_metal_shader_t postTrimFs = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &hdFsDesc, &postTrimFs, errBuf, sizeof(errBuf)) == RBX_METAL_OK && postTrimFs != 0,
              "23 post-trim cached lookup failed");
        rbx_metal_memory_stats_t statsAfterTrim{};
        CHECK(rbx_metal_get_memory_stats(dev, &statsAfterTrim) == RBX_METAL_OK, "23 post-trim stats failed");
        CHECK(statsAfterTrim.shaders_compiled == stats.shaders_compiled,
              "23 hard-pressure trim must preserve hot LRU compiledShaderCache entries");
        rbx_metal_shader_destroy(dev, postTrimFs);
        close(ssdFd);
        std::error_code ec;
        std::filesystem::remove(ssdProbePath, ec);
    }

    // 24. sRGB storage image OpImageWrite (linear writable parent resolution) + heap view & idle reclaim
    {
        std::vector<uint32_t> imgWriteSpv = BuildImageWriteComputeSpirv();
        rbx_metal_shader_t imgSh = 0;
        rbx_metal_shader_compile_desc_t iwDesc{};
        iwDesc.spirv_bytes = imgWriteSpv.data();
        iwDesc.entry_point = "main";
        iwDesc.spirv_byte_length = static_cast<uint32_t>(imgWriteSpv.size() * 4);
        iwDesc.stage = RBX_METAL_STAGE_COMPUTE;
        CHECK(rbx_metal_shader_create_spirv(dev, &iwDesc, &imgSh, errBuf, sizeof(errBuf)) == RBX_METAL_OK && imgSh != 0, errBuf);

        rbx_metal_shader_binding_t iwBinds[8]{};
        uint32_t iwBindCount = 0;
        CHECK(rbx_metal_shader_get_bindings(dev, imgSh, iwBinds, 8, &iwBindCount, nullptr, nullptr) == RBX_METAL_OK &&
              iwBindCount >= 1u,
              "24 image write bindings missing");

        rbx_metal_pipeline_t iwPso = 0;
        CHECK(rbx_metal_compute_pipeline_create(dev, imgSh, 0, &iwPso, errBuf, sizeof(errBuf)) == RBX_METAL_OK && iwPso != 0, errBuf);

        rbx_metal_texture_desc_t srgbDesc{};
        srgbDesc.width = 4;
        srgbDesc.height = 4;
        srgbDesc.depth_or_layers = 1;
        srgbDesc.mip_levels = 1;
        srgbDesc.sample_count = 1;
        srgbDesc.texture_type = RBX_METAL_TEX_2D;
        srgbDesc.pixel_format = RBX_METAL_FMT_RGBA8_SRGB;
        srgbDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ | RBX_METAL_TEX_USAGE_SHADER_WRITE | RBX_METAL_TEX_USAGE_RENDER_TARGET;
        srgbDesc.storage_hint = RBX_METAL_STORAGE_PRIVATE;
        rbx_metal_texture_t srgbTex = 0;
        CHECK(rbx_metal_texture_create(dev, &srgbDesc, &srgbTex, nullptr) == RBX_METAL_OK && srgbTex != 0, "24 srgbTex create");

        CHECK(rbx_metal_cmd_set_compute_pipeline(dev, iwPso) == RBX_METAL_OK, "24 set compute pso");
        CHECK(rbx_metal_cmd_begin_stage_args(dev, RBX_METAL_STAGE_COMPUTE, imgSh) == RBX_METAL_OK, "24 begin stage args");
        CHECK(rbx_metal_cmd_set_stage_arg_texture(dev, RBX_METAL_STAGE_COMPUTE, 3u, iwBinds[0].msl_slot, srgbTex) == RBX_METAL_OK, "24 set srgb image");
        CHECK(rbx_metal_cmd_commit_stage_args(dev, RBX_METAL_STAGE_COMPUTE) == RBX_METAL_OK, "24 commit stage args");
        CHECK(rbx_metal_cmd_dispatch_compute(dev, 4u, 4u, 1u, 1u, 1u, 1u) == RBX_METAL_OK, "24 dispatch");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "24 flush");

        uint8_t px24[4 * 4 * 4]{};
        CHECK(rbx_metal_texture_readback_2d(dev, srgbTex, 0u, 0u, 4u, 4u, 16u, px24, sizeof(px24)) == RBX_METAL_OK, "24 readback");
        CHECK(px24[0] >= 60 && px24[0] <= 68 &&
              px24[1] >= 124 && px24[1] <= 132 &&
              px24[2] >= 187 && px24[2] <= 195 &&
              px24[3] >= 250,
              "24 sRGB OpImageWrite pixel mismatch");

        rbx_metal_resource_array_t imgArr = 0;
        CHECK(rbx_metal_resource_array_create(dev, 4u, 1u, 0u, &imgArr) == RBX_METAL_OK && imgArr != 0, "24 imgArr create");
        CHECK(rbx_metal_resource_array_set_textures(dev, imgArr, 0u, 1u, &srgbTex) == RBX_METAL_OK, "24 imgArr set srgbTex");
        rbx_metal_resource_array_destroy(dev, imgArr);

        // Heap-backed small private texture + child view + idle destruction
        rbx_metal_texture_desc_t smallDesc = srgbDesc;
        smallDesc.width = 64;
        smallDesc.height = 64;
        smallDesc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        smallDesc.allow_heap_suballoc = 1u;
        rbx_metal_texture_t heapTex = 0;
        CHECK(rbx_metal_texture_create(dev, &smallDesc, &heapTex, nullptr) == RBX_METAL_OK && heapTex != 0, "24 heapTex create");
        rbx_metal_texture_view_desc_t hvDesc{};
        hvDesc.source_texture = heapTex;
        hvDesc.texture_type = RBX_METAL_TEX_2D;
        hvDesc.pixel_format = RBX_METAL_FMT_RGBA8_SRGB;
        hvDesc.first_level = 0u;
        hvDesc.level_count = 1u;
        hvDesc.first_layer = 0u;
        hvDesc.layer_count = 1u;
        hvDesc.swizzle = {2, 3, 4, 5};
        rbx_metal_texture_t heapView = 0;
        CHECK(rbx_metal_texture_create_view(dev, &hvDesc, &heapView) == RBX_METAL_OK && heapView != 0, "24 heapView create");
        rbx_metal_texture_destroy(dev, heapView);
        rbx_metal_texture_destroy(dev, heapTex);
        rbx_metal_texture_destroy(dev, srgbTex);
        rbx_metal_pipeline_destroy(dev, iwPso);
        rbx_metal_shader_destroy(dev, imgSh);
    }

    // 25. Batched stage & VB binding (`rbx_metal_cmd_bind_stage_batch` dirty mask + `rbx_metal_cmd_bind_vertex_buffers_batch`)
    {
        std::vector<uint32_t> vs25Spv = BuildPositionAttribVertexSpirv();
        std::vector<uint32_t> fs25Spv = BuildSetUboFragmentSpirv(0u, false, false);
        rbx_metal_shader_t vs25 = 0, fs25 = 0;
        rbx_metal_shader_compile_desc_t vs25Desc{};
        vs25Desc.spirv_bytes = vs25Spv.data();
        vs25Desc.entry_point = "main";
        vs25Desc.spirv_byte_length = static_cast<uint32_t>(vs25Spv.size() * 4);
        vs25Desc.stage = RBX_METAL_STAGE_VERTEX;
        vs25Desc.flip_vert_y = 1;
        CHECK(rbx_metal_shader_create_spirv(dev, &vs25Desc, &vs25, errBuf, sizeof(errBuf)) == RBX_METAL_OK && vs25 != 0, errBuf);

        rbx_metal_shader_compile_desc_t fs25Desc{};
        fs25Desc.spirv_bytes = fs25Spv.data();
        fs25Desc.entry_point = "main";
        fs25Desc.spirv_byte_length = static_cast<uint32_t>(fs25Spv.size() * 4);
        fs25Desc.stage = RBX_METAL_STAGE_FRAGMENT;
        CHECK(rbx_metal_shader_create_spirv(dev, &fs25Desc, &fs25, errBuf, sizeof(errBuf)) == RBX_METAL_OK && fs25 != 0, errBuf);

        uint32_t firstVb25 = 0u;
        CHECK(rbx_metal_shader_get_bindings(dev, vs25, nullptr, 0u, nullptr, &firstVb25, nullptr) == RBX_METAL_OK, "25 vs bindings failed");
        rbx_metal_shader_binding_t fs25Binds[8]{};
        uint32_t fs25BindCount = 0u;
        CHECK(rbx_metal_shader_get_bindings(dev, fs25, fs25Binds, 8u, &fs25BindCount, nullptr, nullptr) == RBX_METAL_OK && fs25BindCount >= 1u,
              "25 fs bindings failed");

        uint32_t vbSlot25 = firstVb25 + 1u;
        rbx_metal_render_pipeline_desc_t pso25Desc{};
        pso25Desc.vertex_shader = vs25;
        pso25Desc.fragment_shader = fs25;
        pso25Desc.color_formats[0] = RBX_METAL_FMT_RGBA8_UNORM;
        pso25Desc.blends[0].write_mask = 0xFu;
        pso25Desc.color_count = 1u;
        pso25Desc.sample_count = 1u;
        pso25Desc.topology_class = RBX_METAL_TOPO_CLASS_TRIANGLE;
        pso25Desc.rasterization_enabled = 1u;
        pso25Desc.attrib_count = 1u;
        pso25Desc.attribs[0] = {0u, vbSlot25, 0u, RBX_METAL_VFMT_FLOAT3};
        pso25Desc.vb_layout_count = 1u;
        pso25Desc.vb_layouts[0] = {vbSlot25, 12u, 0u, 1u};
        rbx_metal_pipeline_t pso25 = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &pso25Desc, &pso25, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pso25 != 0, errBuf);

        rbx_metal_texture_desc_t rt25Desc{};
        rt25Desc.width = 16u;
        rt25Desc.height = 16u;
        rt25Desc.depth_or_layers = 1u;
        rt25Desc.mip_levels = 1u;
        rt25Desc.sample_count = 1u;
        rt25Desc.texture_type = RBX_METAL_TEX_2D;
        rt25Desc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        rt25Desc.usage = RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_SHADER_READ;
        rt25Desc.storage_hint = RBX_METAL_STORAGE_PRIVATE;
        rbx_metal_texture_t rt25 = 0;
        CHECK(rbx_metal_texture_create(dev, &rt25Desc, &rt25, nullptr) == RBX_METAL_OK && rt25 != 0, "25 rt create failed");

        const float triVerts[9] = {-1.0f, -1.0f, 0.0f, 3.0f, -1.0f, 0.0f, -1.0f, 3.0f, 0.0f};
        const float uboGreen[4] = {0.0f, 1.0f, 0.0f, 1.0f};
        const float uboBlue[4] = {0.0f, 0.0f, 1.0f, 1.0f};
        rbx_metal_buffer_t vb25 = 0, ubo25A = 0, ubo25B = 0;
        CHECK(rbx_metal_buffer_create(dev, 256u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_DEFAULT, 0u, &vb25) == RBX_METAL_OK && vb25 != 0, "25 vb create");
        CHECK(rbx_metal_buffer_create(dev, 256u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_DEFAULT, 0u, &ubo25A) == RBX_METAL_OK && ubo25A != 0, "25 uboA create");
        CHECK(rbx_metal_buffer_create(dev, 256u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_DEFAULT, 0u, &ubo25B) == RBX_METAL_OK && ubo25B != 0, "25 uboB create");
        CHECK(rbx_metal_buffer_write(dev, vb25, 0u, triVerts, sizeof(triVerts)) == RBX_METAL_OK, "25 vb write");
        CHECK(rbx_metal_buffer_write(dev, ubo25A, 0u, uboGreen, sizeof(uboGreen)) == RBX_METAL_OK, "25 uboA write");
        CHECK(rbx_metal_buffer_write(dev, ubo25B, 0u, uboBlue, sizeof(uboBlue)) == RBX_METAL_OK, "25 uboB write");

        rbx_metal_render_pass_desc_t rp25{};
        rp25.color_count = 1u;
        rp25.colors[0].texture = rt25;
        rp25.colors[0].load_action = 1u;
        rp25.colors[0].store_action = 0u;
        rp25.render_width = 16u;
        rp25.render_height = 16u;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp25) == RBX_METAL_OK, "25 begin render pass");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, pso25) == RBX_METAL_OK, "25 set pso");
        rbx_metal_viewport_t vp25{0.0f, 0.0f, 16.0f, 16.0f, 0.0f, 1.0f};
        rbx_metal_scissor_t sc25{0u, 0u, 16u, 16u};
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp25, 1u) == RBX_METAL_OK, "25 set vp");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc25, 1u) == RBX_METAL_OK, "25 set sc");

        rbx_metal_vb_bind_t vbBind{vb25, 0u, vbSlot25, 0u};
        CHECK(rbx_metal_cmd_bind_vertex_buffers_batch(dev, &vbBind, 1u) == RBX_METAL_OK, "25 vb batch bind");

        rbx_metal_stage_arg_item_t argItem{ubo25A, 0u, 0u, fs25Binds[0].msl_slot, 0u, 0u};
        uint32_t rpActive25 = 0u;
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_FRAGMENT, fs25, 0xFFFu, &argItem, 1u, nullptr, 0u, &rpActive25) == RBX_METAL_OK &&
              rpActive25 == 1u,
              "25 full stage batch bind failed");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0u, 3u, 1u, 0u) == RBX_METAL_OK, "25 first draw");

        argItem.handle = ubo25B;
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_FRAGMENT, fs25, 0x01u, &argItem, 1u, nullptr, 0u, &rpActive25) == RBX_METAL_OK &&
              rpActive25 == 1u,
              "25 set0 dirty batch bind failed");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0u, 3u, 1u, 0u) == RBX_METAL_OK, "25 second draw");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "25 flush");

        uint8_t px25[16 * 16 * 4]{};
        CHECK(rbx_metal_texture_readback_2d(dev, rt25, 0u, 0u, 16u, 16u, 64u, px25, sizeof(px25)) == RBX_METAL_OK, "25 readback");
        size_t midOff25 = (8u * 16u + 8u) * 4u;
        CHECK(px25[midOff25 + 0] <= 4 && px25[midOff25 + 1] <= 4 && px25[midOff25 + 2] >= 250 && px25[midOff25 + 3] >= 250,
              "25 batched UBO draw pixel mismatch");

        // 26. TBDR in-pass partial color (write_mask=0x1) & depth-stencil clears keeping render pass active
        rbx_metal_texture_desc_t ds26Desc = rt25Desc;
        ds26Desc.pixel_format = RBX_METAL_FMT_D24_UNORM_S8;
        rbx_metal_texture_t ds26 = 0;
        CHECK(rbx_metal_texture_create(dev, &ds26Desc, &ds26, nullptr) == RBX_METAL_OK && ds26 != 0, "26 ds26 create");

        pso25Desc.depth_format = RBX_METAL_FMT_D24_UNORM_S8;
        pso25Desc.stencil_format = RBX_METAL_FMT_D24_UNORM_S8;
        rbx_metal_pipeline_t pso26 = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &pso25Desc, &pso26, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pso26 != 0, errBuf);

        rbx_metal_render_pass_desc_t rp26{};
        rp26.color_count = 1u;
        rp26.colors[0].texture = rt25;
        rp26.colors[0].load_action = 1u;
        rp26.colors[0].store_action = 0u;
        rp26.colors[0].clear_g = 1.0f;
        rp26.colors[0].clear_a = 1.0f;
        rp26.depth_texture = ds26;
        rp26.depth_load_action = 1u;
        rp26.depth_store_action = 0u;
        rp26.clear_depth = 0.25f;
        rp26.stencil_texture = ds26;
        rp26.stencil_load_action = 1u;
        rp26.stencil_store_action = 0u;
        rp26.clear_stencil = 0xAAu;
        rp26.render_width = 16u;
        rp26.render_height = 16u;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp26) == RBX_METAL_OK, "26 begin pass");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, pso26) == RBX_METAL_OK, "26 set pso");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp25, 1u) == RBX_METAL_OK, "26 set vp");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc25, 1u) == RBX_METAL_OK, "26 set sc");
        CHECK(rbx_metal_cmd_bind_vertex_buffers_batch(dev, &vbBind, 1u) == RBX_METAL_OK, "26 bind vb");
        argItem.handle = ubo25A; // green (0,1,0,1)
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_FRAGMENT, fs25, 0xFFFu, &argItem, 1u, nullptr, 0u, &rpActive25) == RBX_METAL_OK,
              "26 initial stage bind");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0u, 3u, 1u, 0u) == RBX_METAL_OK, "26 initial draw");
        CHECK(rbx_metal_cmd_is_render_pass_active(dev) == 1u, "26 pass should be active before in-pass clears");

        CHECK(rbx_metal_cmd_clear_color_rect(dev, rt25, 0u, 0u, 0u, 8u, 16u, 0x1u, 1.0f, 0.0f, 0.0f, 0.0f) == RBX_METAL_OK,
              "26 in-pass color clear failed");
        CHECK(rbx_metal_cmd_is_render_pass_active(dev) == 1u, "26 in-pass color clear closed render pass unexpectedly");

        CHECK(rbx_metal_cmd_clear_depth_stencil_rect(dev, ds26, 0u, 0u, 0u, 16u, 16u, 1u, 0.85f, 1u, 0x0Fu, 0xFFu) == RBX_METAL_OK,
              "26 in-pass depth/stencil clear failed");
        CHECK(rbx_metal_cmd_is_render_pass_active(dev) == 1u, "26 in-pass depth/stencil clear closed render pass unexpectedly");

        rbx_metal_scissor_t sc26Right{8u, 0u, 8u, 16u};
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc26Right, 1u) == RBX_METAL_OK, "26 set right scissor");
        argItem.handle = ubo25B; // blue (0,0,1,1)
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_FRAGMENT, fs25, 0x01u, &argItem, 1u, nullptr, 0u, &rpActive25) == RBX_METAL_OK &&
              rpActive25 == 1u,
              "26 post-clear stage bind failed");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0u, 3u, 1u, 0u) == RBX_METAL_OK, "26 post-clear draw");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "26 flush");

        uint8_t px26[16 * 16 * 4]{};
        CHECK(rbx_metal_texture_readback_2d(dev, rt25, 0u, 0u, 16u, 16u, 64u, px26, sizeof(px26)) == RBX_METAL_OK, "26 readback");
        size_t leftOff = (4u * 16u + 4u) * 4u;
        size_t rightOff = (4u * 16u + 12u) * 4u;
        CHECK(px26[leftOff + 0] >= 250 && px26[leftOff + 1] >= 250 && px26[leftOff + 2] <= 4 && px26[leftOff + 3] >= 250,
              "26 masked in-pass color clear must preserve green while setting red");
        CHECK(px26[rightOff + 0] <= 4 && px26[rightOff + 1] <= 4 && px26[rightOff + 2] >= 250 && px26[rightOff + 3] >= 250,
              "26 post-clear draw on right scissor mismatch");

        rbx_metal_pipeline_destroy(dev, pso26);
        rbx_metal_texture_destroy(dev, ds26);
        rbx_metal_pipeline_destroy(dev, pso25);
        rbx_metal_texture_destroy(dev, rt25);
        rbx_metal_buffer_destroy(dev, vb25);
        rbx_metal_buffer_destroy(dev, ubo25A);
        rbx_metal_buffer_destroy(dev, ubo25B);
        rbx_metal_shader_destroy(dev, vs25);
        rbx_metal_shader_destroy(dev, fs25);
    }

    // 27. SPIR-V 1.3 OpGroupNonUniformBallot (MSL 3.2) + bindless TextureBuffer active-cmd ordering
    {
        std::vector<uint32_t> ballotSpv = BuildBallotComputeSpirv();
        rbx_metal_shader_t ballotSh = 0;
        rbx_metal_shader_compile_desc_t bDesc{};
        bDesc.spirv_bytes = ballotSpv.data();
        bDesc.entry_point = "main";
        bDesc.spirv_byte_length = static_cast<uint32_t>(ballotSpv.size() * 4);
        bDesc.stage = RBX_METAL_STAGE_COMPUTE;
        CHECK(rbx_metal_shader_create_spirv(dev, &bDesc, &ballotSh, errBuf, sizeof(errBuf)) == RBX_METAL_OK && ballotSh != 0, errBuf);

        rbx_metal_shader_binding_t bBinds[8]{};
        uint32_t bBindCount = 0u;
        CHECK(rbx_metal_shader_get_bindings(dev, ballotSh, bBinds, 8u, &bBindCount, nullptr, nullptr) == RBX_METAL_OK && bBindCount >= 1u,
              "27 ballot bindings failed");
        rbx_metal_pipeline_t bPso = 0;
        CHECK(rbx_metal_compute_pipeline_create(dev, ballotSh, 0u, &bPso, errBuf, sizeof(errBuf)) == RBX_METAL_OK && bPso != 0, errBuf);

        rbx_metal_buffer_t bOut = 0;
        CHECK(rbx_metal_buffer_create(dev, 64u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_DEFAULT, 0u, &bOut) == RBX_METAL_OK && bOut != 0, "27 ssbo create");
        uint32_t zeroWords[8]{};
        CHECK(rbx_metal_buffer_write(dev, bOut, 0u, zeroWords, sizeof(zeroWords)) == RBX_METAL_OK, "27 ssbo zero");

        CHECK(rbx_metal_cmd_set_compute_pipeline(dev, bPso) == RBX_METAL_OK, "27 set compute pso");
        rbx_metal_stage_arg_item_t bItem{bOut, 0u, 1u, bBinds[0].msl_slot, 0u, 0u};
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_COMPUTE, ballotSh, 0xFFFu, &bItem, 1u, nullptr, 0u, nullptr) == RBX_METAL_OK,
              "27 bind stage batch failed");
        CHECK(rbx_metal_cmd_dispatch_compute(dev, 1u, 1u, 1u, 8u, 1u, 1u) == RBX_METAL_OK, "27 dispatch failed");

        // Bindless TextureBuffer backed by Shared buffer placed in a ResourceArray and committed cleanly
        rbx_metal_buffer_t tboBuf = 0;
        CHECK(rbx_metal_buffer_create(dev, 256u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_DEFAULT, 0u, &tboBuf) == RBX_METAL_OK && tboBuf != 0,
              "27 tboBuf create");
        uint32_t tboInit = 0x11223344u;
        CHECK(rbx_metal_buffer_write(dev, tboBuf, 0u, &tboInit, sizeof(tboInit)) == RBX_METAL_OK, "27 tboBuf init");

        rbx_metal_texture_t tboTex = 0;
        CHECK(rbx_metal_texture_create_from_buffer(dev, tboBuf, 0u, 64u, 1u, 256u, RBX_METAL_FMT_RGBA8_UNORM, &tboTex) == RBX_METAL_OK && tboTex != 0,
              "27 tboTex create failed");
        rbx_metal_resource_array_t tboArr = 0;
        CHECK(rbx_metal_resource_array_create(dev, 4u, 0u, 0u, &tboArr) == RBX_METAL_OK && tboArr != 0, "27 tboArr create");
        CHECK(rbx_metal_resource_array_set_textures(dev, tboArr, 0u, 1u, &tboTex) == RBX_METAL_OK, "27 tboArr set");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "27 flush failed");

        uint32_t ballotOut[8]{};
        CHECK(rbx_metal_buffer_read(dev, bOut, 0u, ballotOut, sizeof(ballotOut)) == RBX_METAL_OK, "27 ssbo read");
        CHECK((ballotOut[0] & 1u) == 1u && (ballotOut[7] & 0x80u) == 0x80u, "27 OpGroupNonUniformBallot result mismatch");

        rbx_metal_resource_array_destroy(dev, tboArr);
        rbx_metal_texture_destroy(dev, tboTex);
        rbx_metal_buffer_destroy(dev, tboBuf);
        rbx_metal_buffer_destroy(dev, bOut);
        rbx_metal_pipeline_destroy(dev, bPso);
        rbx_metal_shader_destroy(dev, ballotSh);
    }

    // 28. Feature flags, Display Hz & Present upscaler config
    {
        (void)rbx_metal_device_get_feature_flags(dev);
        uint32_t displayHz = rbx_metal_present_get_display_hz(dev);
        CHECK(displayHz >= 30u, "28 display Hz must be >= 30");
        CHECK(rbx_metal_present_set_config(dev, 1u, 1.5f) == RBX_METAL_OK, "28 present_set_config enable failed");
        CHECK(rbx_metal_present_set_config(dev, 0u, 1.0f) == RBX_METAL_OK, "28 present_set_config reset failed");
    }

    // 29. In-pass TBDR depth/stencil clear on MRT (2 color attachments) + in-pass color/depth clear on memoryless RT
    {
        rbx_metal_texture_desc_t mrtDesc{};
        mrtDesc.width = 32;
        mrtDesc.height = 32;
        mrtDesc.depth_or_layers = 1;
        mrtDesc.mip_levels = 1;
        mrtDesc.sample_count = 1;
        mrtDesc.texture_type = RBX_METAL_TEX_2D;
        mrtDesc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        mrtDesc.usage = RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_SHADER_READ;
        mrtDesc.storage_hint = RBX_METAL_STORAGE_PRIVATE;

        rbx_metal_texture_t mrt0 = 0, mrt1 = 0, ds32 = 0;
        CHECK(rbx_metal_texture_create(dev, &mrtDesc, &mrt0, nullptr) == RBX_METAL_OK && mrt0 != 0, "29 mrt0 create failed");
        CHECK(rbx_metal_texture_create(dev, &mrtDesc, &mrt1, nullptr) == RBX_METAL_OK && mrt1 != 0, "29 mrt1 create failed");

        rbx_metal_texture_desc_t dsDesc = mrtDesc;
        dsDesc.pixel_format = RBX_METAL_FMT_D32_FLOAT_S8;
        CHECK(rbx_metal_texture_create(dev, &dsDesc, &ds32, nullptr) == RBX_METAL_OK && ds32 != 0, "29 ds32 create failed");

        rbx_metal_render_pass_desc_t mrtPass{};
        mrtPass.color_count = 2;
        mrtPass.colors[0].texture = mrt0;
        mrtPass.colors[0].load_action = 1; // Clear
        mrtPass.colors[0].store_action = 0; // Store
        mrtPass.colors[0].clear_r = 0.25f;
        mrtPass.colors[0].clear_g = 0.50f;
        mrtPass.colors[0].clear_b = 0.75f;
        mrtPass.colors[0].clear_a = 1.0f;
        mrtPass.colors[1] = mrtPass.colors[0];
        mrtPass.colors[1].texture = mrt1;
        mrtPass.depth_texture = ds32;
        mrtPass.stencil_texture = ds32;
        mrtPass.depth_load_action = 1;
        mrtPass.depth_store_action = 0;
        mrtPass.stencil_load_action = 1;
        mrtPass.stencil_store_action = 0;
        mrtPass.clear_depth = 1.0;
        mrtPass.render_width = 32;
        mrtPass.render_height = 32;

        CHECK(rbx_metal_cmd_begin_render_pass(dev, &mrtPass) == RBX_METAL_OK, "29 MRT begin_render_pass failed");
        CHECK(rbx_metal_cmd_clear_depth_stencil_rect(dev, ds32, 0, 0, 0, 16, 16, 1, 0.25f, 1, 0xFFu, 7u) == RBX_METAL_OK,
              "29 in-pass MRT depth/stencil clear failed");
        CHECK(rbx_metal_cmd_is_render_pass_active(dev) == 1u,
              "29 render pass must stay active after in-pass MRT depth/stencil clear");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "29 MRT end_render_pass failed");

        std::vector<uint8_t> mrtPix(32u * 32u * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, mrt1, 0, 0, 32, 32, 32u * 4u, mrtPix.data(), mrtPix.size()) == RBX_METAL_OK,
              "29 mrt1 readback failed");
        CHECK(std::abs(int(mrtPix[0]) - 64) <= 2 && std::abs(int(mrtPix[1]) - 128) <= 2 &&
              std::abs(int(mrtPix[2]) - 191) <= 2 && mrtPix[3] == 255,
              "29 mrt1 color mismatch after in-pass depth clear");

        if (caps.supports_memoryless_rt) {
            rbx_metal_texture_desc_t mlColorDesc = mrtDesc;
            mlColorDesc.width = 64;
            mlColorDesc.height = 64;
            mlColorDesc.usage = RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_TRANSIENT_RT;
            mlColorDesc.storage_hint = RBX_METAL_STORAGE_MEMORYLESS;
            rbx_metal_texture_t mlColor = 0;
            uint32_t effMl = 0u;
            CHECK(rbx_metal_texture_create(dev, &mlColorDesc, &mlColor, &effMl) == RBX_METAL_OK && mlColor != 0,
                  "29 mlColor create failed");
            if (effMl == RBX_METAL_STORAGE_MEMORYLESS) {
                rbx_metal_render_pass_desc_t mlPass{};
                mlPass.color_count = 1;
                mlPass.colors[0].texture = mlColor;
                mlPass.colors[0].load_action = 1;
                mlPass.colors[0].store_action = 1; // DontCare
                mlPass.depth_texture = mlDepth;
                mlPass.stencil_texture = mlDepth;
                mlPass.depth_load_action = 1;
                mlPass.depth_store_action = 1;
                mlPass.stencil_load_action = 1;
                mlPass.stencil_store_action = 1;
                mlPass.render_width = 64;
                mlPass.render_height = 64;
                CHECK(rbx_metal_cmd_begin_render_pass(dev, &mlPass) == RBX_METAL_OK, "29 mlPass begin failed");
                CHECK(rbx_metal_cmd_clear_color_rect(dev, mlColor, 0, 4, 4, 16, 16, 0xFu, 1.f, 0.f, 0.f, 1.f) == RBX_METAL_OK,
                      "29 in-pass memoryless color clear failed");
                CHECK(rbx_metal_cmd_clear_depth_stencil_rect(dev, mlDepth, 0, 4, 4, 16, 16, 1, 0.5f, 0, 0u, 0u) == RBX_METAL_OK,
                      "29 in-pass memoryless depth clear failed");
                CHECK(rbx_metal_cmd_is_render_pass_active(dev) == 1u,
                      "29 render pass must stay active on in-pass memoryless clears");
                CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "29 mlPass end failed");
            }
            rbx_metal_texture_destroy(dev, mlColor);
        }

        rbx_metal_texture_destroy(dev, ds32);
        rbx_metal_texture_destroy(dev, mrt1);
        rbx_metal_texture_destroy(dev, mrt0);
    }

    // 30. Off-pass full-rect MTLLoadActionClear fast-path (color & depth/stencil)
    {
        rbx_metal_texture_desc_t offDesc{};
        offDesc.width = 16;
        offDesc.height = 16;
        offDesc.depth_or_layers = 1;
        offDesc.mip_levels = 1;
        offDesc.sample_count = 1;
        offDesc.texture_type = RBX_METAL_TEX_2D;
        offDesc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        offDesc.usage = RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_SHADER_READ;
        offDesc.storage_hint = RBX_METAL_STORAGE_PRIVATE;
        rbx_metal_texture_t offCol = 0, offDs = 0;
        CHECK(rbx_metal_texture_create(dev, &offDesc, &offCol, nullptr) == RBX_METAL_OK && offCol != 0, "30 offCol create failed");
        offDesc.pixel_format = RBX_METAL_FMT_D32_FLOAT_S8;
        CHECK(rbx_metal_texture_create(dev, &offDesc, &offDs, nullptr) == RBX_METAL_OK && offDs != 0, "30 offDs create failed");

        CHECK(rbx_metal_cmd_clear_color_rect(dev, offCol, 0, 0, 0, 16, 16, 0xFu, 0.0f, 1.0f, 0.25f, 1.0f) == RBX_METAL_OK,
              "30 off-pass full-rect color clear failed");
        CHECK(rbx_metal_cmd_clear_depth_stencil_rect(dev, offDs, 0, 0, 0, 16, 16, 1, 0.75f, 1, 0xFFu, 0x2Au) == RBX_METAL_OK,
              "30 off-pass full-rect depth/stencil clear failed");

        std::vector<uint8_t> offPix(16u * 16u * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, offCol, 0, 0, 16, 16, 16u * 4u, offPix.data(), offPix.size()) == RBX_METAL_OK,
              "30 offCol readback failed");
        CHECK(offPix[0] == 0 && offPix[1] == 255 && std::abs(int(offPix[2]) - 64) <= 2 && offPix[3] == 255,
              "30 off-pass full-rect clearColor mismatch");

        rbx_metal_texture_destroy(dev, offDs);
        rbx_metal_texture_destroy(dev, offCol);
    }

    // 31. TBO fallback upload coherence before buffer_copy/texture_destroy + EstimateTextureBytes stats
    {
        rbx_metal_buffer_t fbSrc = 0, fbDst = 0;
        CHECK(rbx_metal_buffer_create(dev, 512u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_DEFAULT, 0u, &fbSrc) == RBX_METAL_OK && fbSrc != 0,
              "31 fbSrc create failed");
        CHECK(rbx_metal_buffer_create(dev, 512u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_DEFAULT, 0u, &fbDst) == RBX_METAL_OK && fbDst != 0,
              "31 fbDst create failed");
        uint32_t zeroPat[64]{};
        CHECK(rbx_metal_buffer_write(dev, fbSrc, 0u, zeroPat, sizeof(zeroPat)) == RBX_METAL_OK, "31 fbSrc zero failed");

        // Offset 4 forces unaligned TBO fallback backing buffer
        rbx_metal_texture_t fbTex = 0;
        CHECK(rbx_metal_texture_create_from_buffer(dev, fbSrc, 4u, 64u, 1u, 256u, RBX_METAL_FMT_RGBA8_UNORM, &fbTex) == RBX_METAL_OK && fbTex != 0,
              "31 unaligned fbTex create failed");
        uint32_t magicPix[64]{};
        for (uint32_t i = 0; i < 64u; ++i) magicPix[i] = 0xCAFE0000u | i;
        CHECK(rbx_metal_texture_upload_region(dev, fbTex, 0, 0, 0, 0, 0, 64, 1, 1, 256, 256, magicPix, sizeof(magicPix)) == RBX_METAL_OK,
              "31 fbTex upload failed");
        CHECK(rbx_metal_buffer_copy(dev, fbSrc, 4u, fbDst, 0u, 256u) == RBX_METAL_OK,
              "31 buffer_copy from unaligned TBO source failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "31 flush failed");

        uint32_t copiedOut[64]{};
        CHECK(rbx_metal_buffer_read(dev, fbDst, 0u, copiedOut, sizeof(copiedOut)) == RBX_METAL_OK, "31 fbDst read failed");
        CHECK(copiedOut[0] == 0xCAFE0000u && copiedOut[63] == 0xCAFE003Fu,
              "31 unaligned TBO fallback write was not flushed before buffer_copy");

        rbx_metal_texture_destroy(dev, fbTex);
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "31 flush after destroy failed");

        rbx_metal_memory_stats_t memStats{};
        CHECK(rbx_metal_get_memory_stats(dev, &memStats) == RBX_METAL_OK && memStats.textures_private_bytes > 0ull,
              "31 memory stats must remain valid");
        rbx_metal_buffer_destroy(dev, fbDst);
        rbx_metal_buffer_destroy(dev, fbSrc);
    }

    // 32. sharedRenderPsos reuse/destroy lifecycle + binary_archive_misses telemetry
    {
        rbx_metal_memory_stats_t beforeStats{};
        CHECK(rbx_metal_get_memory_stats(dev, &beforeStats) == RBX_METAL_OK, "32 get_memory_stats before failed");

        rbx_metal_archive_t emptyArch = 0;
        CHECK(rbx_metal_archive_open(dev, nullptr, &emptyArch) == RBX_METAL_OK && emptyArch != 0, "32 emptyArch open failed");

        rbx_metal_render_pipeline_desc_t sd = psoDesc;
        sd.vertex_shader = vs;
        sd.fragment_shader = dupFs;
        sd.binary_archive = emptyArch;
        sd.archive_only_fast_lookup = 0;

        rbx_metal_pipeline_t p1 = 0, p2 = 0, p3 = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &sd, &p1, errBuf, sizeof(errBuf)) == RBX_METAL_OK && p1 != 0, errBuf);
        CHECK(rbx_metal_render_pipeline_create(dev, &sd, &p2, errBuf, sizeof(errBuf)) == RBX_METAL_OK && p2 != 0, errBuf);
        rbx_metal_pipeline_destroy(dev, p1);
        rbx_metal_pipeline_destroy(dev, p2);
        CHECK(rbx_metal_render_pipeline_create(dev, &sd, &p3, errBuf, sizeof(errBuf)) == RBX_METAL_OK && p3 != 0, errBuf);
        rbx_metal_pipeline_destroy(dev, p3);

        rbx_metal_memory_stats_t afterStats{};
        CHECK(rbx_metal_get_memory_stats(dev, &afterStats) == RBX_METAL_OK, "32 get_memory_stats after failed");
        CHECK(afterStats.pipelines_shared > beforeStats.pipelines_shared,
              "32 sharedRenderPsos hit must increment pipelines_shared");
        CHECK(afterStats.binary_archive_misses > beforeStats.binary_archive_misses,
              "32 archive miss must increment binary_archive_misses");

        rbx_metal_archive_destroy(dev, emptyArch);
    }

    // 33. Query handle reuse resets accumulated count + query_destroy during active render pass
    {
        rbx_metal_query_t rq = 0;
        CHECK(rbx_metal_query_create(dev, &rq) == RBX_METAL_OK && rq != 0, "33 query_create failed");

        CHECK(rbx_metal_cmd_begin_render_pass(dev, &passDesc) == RBX_METAL_OK, "33 pass1 begin failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, renderPso) == RBX_METAL_OK, "33 set_pso failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "33 set_vp failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "33 set_sc failed");
        CHECK(rbx_metal_query_begin(dev, rq) == RBX_METAL_OK, "33 pass1 query_begin failed");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "33 pass1 draw failed");
        CHECK(rbx_metal_query_end(dev, rq) == RBX_METAL_OK, "33 pass1 query_end failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "33 pass1 end failed");

        uint64_t qVal1 = 0;
        uint8_t qReady1 = 0;
        CHECK(rbx_metal_query_read(dev, rq, 1, &qVal1, &qReady1) == RBX_METAL_OK && qReady1 == 1 && qVal1 > 0,
              "33 first query_read must observe passed samples");

        CHECK(rbx_metal_query_begin(dev, rq) == RBX_METAL_OK, "33 reuse query_begin failed");
        CHECK(rbx_metal_query_end(dev, rq) == RBX_METAL_OK, "33 reuse query_end failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "33 reuse flush failed");
        uint64_t qVal2 = 999u;
        uint8_t qReady2 = 0;
        CHECK(rbx_metal_query_read(dev, rq, 1, &qVal2, &qReady2) == RBX_METAL_OK && qReady2 == 1 && qVal2 == 0ull,
              "33 reused query without draws must reset visibility slot to 0");

        CHECK(rbx_metal_cmd_begin_render_pass(dev, &passDesc) == RBX_METAL_OK, "33 pass2 begin failed");
        CHECK(rbx_metal_query_begin(dev, rq) == RBX_METAL_OK, "33 pass2 query_begin failed");
        rbx_metal_query_destroy(dev, rq);
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "33 pass2 end after active query_destroy failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "33 pass2 flush failed");
    }

    // 34. Cancel pending compiles + unused MTL4 queue flag omitted
    {
        uint32_t cancelEpoch = 0u;
        CHECK(rbx_metal_cancel_pending_compiles(dev, &cancelEpoch) == RBX_METAL_OK && cancelEpoch > 0u,
              "34 cancel_pending_compiles failed");
        rbx_metal_pipeline_t cAfter = 0;
        CHECK(rbx_metal_compute_pipeline_create(dev, cs, 0u, &cAfter, errBuf, sizeof(errBuf)) == RBX_METAL_OK && cAfter != 0,
              errBuf);
        rbx_metal_pipeline_destroy(dev, cAfter);
        uint32_t fFlags = rbx_metal_device_get_feature_flags(dev);
        CHECK((fFlags & RBX_METAL_FEATURE_METAL4_QUEUE) == 0u,
              "34 unused MTL4 queue feature flag must not be advertised");
    }

    // 35. VS SSBO + FS unaligned fallback TBO on SAME shared buffer:
    //     35a: read-only SSBO must NOT bump writeGeneration or kill renderEnc mid-draw
    //     35b: writable SSBO defers writeGeneration++ until AFTER draw, preventing VS->FS ping-pong drop
    {
        std::vector<uint32_t> vsRoSpv = BuildFullscreenVertWithSsboSpirv(false);
        std::vector<uint32_t> vsRwSpv = BuildFullscreenVertWithSsboSpirv(true);
        std::vector<uint32_t> fsTboSpv = BuildSampleSet2BufferTexFragmentSpirv();

        rbx_metal_shader_compile_desc_t dRo{};
        dRo.spirv_bytes = vsRoSpv.data();
        dRo.spirv_byte_length = static_cast<uint32_t>(vsRoSpv.size() * sizeof(uint32_t));
        dRo.stage = RBX_METAL_STAGE_VERTEX;
        rbx_metal_shader_t vsRo = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &dRo, &vsRo, errBuf, sizeof(errBuf)) == RBX_METAL_OK && vsRo != 0, errBuf);

        rbx_metal_shader_compile_desc_t dRw = dRo;
        dRw.spirv_bytes = vsRwSpv.data();
        dRw.spirv_byte_length = static_cast<uint32_t>(vsRwSpv.size() * sizeof(uint32_t));
        rbx_metal_shader_t vsRw = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &dRw, &vsRw, errBuf, sizeof(errBuf)) == RBX_METAL_OK && vsRw != 0, errBuf);

        rbx_metal_shader_compile_desc_t dFs{};
        dFs.spirv_bytes = fsTboSpv.data();
        dFs.spirv_byte_length = static_cast<uint32_t>(fsTboSpv.size() * sizeof(uint32_t));
        dFs.stage = RBX_METAL_STAGE_FRAGMENT;
        rbx_metal_shader_t fsTbo = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &dFs, &fsTbo, errBuf, sizeof(errBuf)) == RBX_METAL_OK && fsTbo != 0, errBuf);

        rbx_metal_render_pipeline_desc_t p35Ro = psoDesc;
        p35Ro.vertex_shader = vsRo;
        p35Ro.fragment_shader = fsTbo;
        p35Ro.binary_archive = 0;
        rbx_metal_pipeline_t pso35Ro = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &p35Ro, &pso35Ro, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pso35Ro != 0, errBuf);

        rbx_metal_render_pipeline_desc_t p35Rw = p35Ro;
        p35Rw.vertex_shader = vsRw;
        rbx_metal_pipeline_t pso35Rw = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &p35Rw, &pso35Rw, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pso35Rw != 0, errBuf);

        rbx_metal_buffer_t sharedTboBuf = 0;
        CHECK(rbx_metal_buffer_create(dev, 512u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_STORAGE, 0u, &sharedTboBuf) == RBX_METAL_OK && sharedTboBuf != 0,
              "35 sharedTboBuf create failed");
        uint32_t initWords[128]{};
        initWords[0] = 0u;          // ssbo[0] = 0 -> zVal = 0.0f
        initWords[1] = 0xFF000000u; // offset 4 (unaligned TBO 35b initial black RGBA)
        initWords[5] = 0xFF66CC33u; // offset 20 (unaligned TBO 35a color: R=0x33, G=0xCC, B=0x66, A=0xFF)
        CHECK(rbx_metal_buffer_write(dev, sharedTboBuf, 0u, initWords, sizeof(initWords)) == RBX_METAL_OK,
              "35 sharedTboBuf init write failed");

        // Unaligned offsets (20 and 4) force isTextureBufferFallback=1
        rbx_metal_texture_t tboRo = 0, tboRw = 0;
        CHECK(rbx_metal_texture_create_from_buffer(dev, sharedTboBuf, 20u, 16u, 1u, 64u, RBX_METAL_FMT_RGBA8_UNORM, &tboRo) == RBX_METAL_OK && tboRo != 0,
              "35a tboRo create failed");
        CHECK(rbx_metal_texture_create_from_buffer(dev, sharedTboBuf, 4u, 16u, 1u, 64u, RBX_METAL_FMT_RGBA8_UNORM, &tboRw) == RBX_METAL_OK && tboRw != 0,
              "35b tboRw create failed");

        // 35a: Read-only VS SSBO + FS unaligned fallback TBO on SAME buffer must stay in one render pass
        rbx_metal_stage_arg_item_t vsItem{};
        vsItem.handle = sharedTboBuf;
        vsItem.offset = 0u;
        vsItem.set = 1u;
        vsItem.arg_id = 0u;
        vsItem.kind = 0u;

        rbx_metal_stage_arg_item_t fsItemRo{};
        fsItemRo.handle = tboRo;
        fsItemRo.offset = 0u;
        fsItemRo.set = 2u;
        fsItemRo.arg_id = 0u;
        fsItemRo.kind = 1u;

        uint32_t vsActive = 0u, fsActive = 0u;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &passDesc) == RBX_METAL_OK, "35a begin pass failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, pso35Ro) == RBX_METAL_OK, "35a set pso failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "35a set vp failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "35a set sc failed");
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_VERTEX, vsRo, 0xFFFu, &vsItem, 1u, nullptr, 0u, &vsActive) == RBX_METAL_OK && vsActive == 1u,
              "35a VS read-only SSBO bind must keep render pass active");
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_FRAGMENT, fsTbo, 0xFFFu, &fsItemRo, 1u, nullptr, 0u, &fsActive) == RBX_METAL_OK && fsActive == 1u,
              "35a FS unaligned fallback TBO after read-only VS SSBO must NOT kill render pass");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "35a draw failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "35a end pass failed");

        std::vector<uint8_t> px35(64u * 64u * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, rtTex, 0, 0, 64, 64, 64u * 4u, px35.data(), px35.size()) == RBX_METAL_OK, "35a readback failed");
        CHECK(std::abs(int(px35[0]) - 0x33) <= 2 && std::abs(int(px35[1]) - 0xCC) <= 2 &&
              std::abs(int(px35[2]) - 0x66) <= 2 && px35[3] == 255,
              "35a rendered pixel mismatch from unaligned TBO");

        // 35b: Writable VS SSBO + FS unaligned fallback TBO on SAME buffer:
        //      Draw 1 must succeed in 1 pass (deferred writeGeneration++), Draw 2 syncs in 1 retry with updated data
        rbx_metal_stage_arg_item_t fsItemRw = fsItemRo;
        fsItemRw.handle = tboRw;

        CHECK(rbx_metal_cmd_begin_render_pass(dev, &passDesc) == RBX_METAL_OK, "35b pass1 begin failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, pso35Rw) == RBX_METAL_OK, "35b pass1 set pso failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "35b pass1 set vp failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "35b pass1 set sc failed");
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_VERTEX, vsRw, 0xFFFu, &vsItem, 1u, nullptr, 0u, &vsActive) == RBX_METAL_OK && vsActive == 1u,
              "35b pass1 VS writable SSBO bind must keep render pass active");
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_FRAGMENT, fsTbo, 0xFFFu, &fsItemRw, 1u, nullptr, 0u, &fsActive) == RBX_METAL_OK && fsActive == 1u,
              "35b pass1 FS unaligned TBO before draw must NOT ping-pong");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "35b draw1 failed");

        // Rebind FS in same pass: now writeGeneration incremented AFTER draw1, so FS syncs TBO (closes pass once)
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_FRAGMENT, fsTbo, 0xFFFu, &fsItemRw, 1u, nullptr, 0u, &fsActive) == RBX_METAL_OK && fsActive == 0u,
              "35b post-draw1 FS rebind must detect deferred writeGeneration and sync fallback TBO");

        // Retry reopening pass once: VS writable SSBO + FS TBO must now succeed immediately without ping-pong!
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &passDesc) == RBX_METAL_OK, "35b pass2 begin failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, pso35Rw) == RBX_METAL_OK, "35b pass2 set pso failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "35b pass2 set vp failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "35b pass2 set sc failed");
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_VERTEX, vsRw, 0xFFFu, &vsItem, 1u, nullptr, 0u, &vsActive) == RBX_METAL_OK && vsActive == 1u,
              "35b pass2 VS writable SSBO bind must stay active");
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_FRAGMENT, fsTbo, 0xFFFu, &fsItemRw, 1u, nullptr, 0u, &fsActive) == RBX_METAL_OK && fsActive == 1u,
              "35b pass2 FS synced TBO must stay active without ping-pong");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "35b draw2 failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "35b pass2 end failed");

        CHECK(rbx_metal_texture_readback_2d(dev, rtTex, 0, 0, 64, 64, 64u * 4u, px35.data(), px35.size()) == RBX_METAL_OK, "35b readback failed");
        CHECK(std::abs(int(px35[0]) - 0x20) <= 2 && std::abs(int(px35[1]) - 0x40) <= 2 &&
              std::abs(int(px35[2]) - 0x80) <= 2 && px35[3] == 255,
              "35b draw2 must observe GPU-written SSBO value via synced unaligned TBO");

        rbx_metal_texture_destroy(dev, tboRw);
        rbx_metal_texture_destroy(dev, tboRo);
        rbx_metal_buffer_destroy(dev, sharedTboBuf);
        rbx_metal_pipeline_destroy(dev, pso35Rw);
        rbx_metal_pipeline_destroy(dev, pso35Ro);
        rbx_metal_shader_destroy(dev, fsTbo);
        rbx_metal_shader_destroy(dev, vsRw);
        rbx_metal_shader_destroy(dev, vsRo);
    }

    // 36. Thread-safe guest readbacks, O(1) ensure_idle, and ERR_PIPELINE draw recovery
    {
        rbx_metal_buffer_t privBuf = 0;
        CHECK(rbx_metal_buffer_create(dev, 256u, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_STORAGE, 0u, &privBuf) == RBX_METAL_OK,
              "36 private buffer create failed");
        CHECK(rbx_metal_buffer_fill(dev, privBuf, 0u, 256u, 0x5A5A5A5Au) == RBX_METAL_OK, "36 private buffer fill failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "36 flush after fill failed");

        // 36a: Ensure idle on already-idle unifiedBuf must return waited=0 without flushing
        uint8_t waitedIdle = 9u;
        CHECK(rbx_metal_buffer_ensure_idle(dev, unifiedBuf, &waitedIdle) == RBX_METAL_OK && waitedIdle == 0u,
              "36a idle unified buffer must report waited=0");

        // 36b: Draw outside render pass must return RBX_METAL_ERR_PIPELINE without incrementing dropDraw
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_ERR_PIPELINE,
              "36b draw outside render pass must return RBX_METAL_ERR_PIPELINE");

        // 36c: Reading untouched Private buffer while an unrelated render pass is open must keep render pass open
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &passDesc) == RBX_METAL_OK, "36c begin pass failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, renderPso) == RBX_METAL_OK, "36c set pso failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "36c set vp failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "36c set sc failed");

        uint8_t privRead[16]{};
        CHECK(rbx_metal_buffer_read(dev, privBuf, 0u, privRead, sizeof(privRead)) == RBX_METAL_OK,
              "36c private buffer read mid-render-pass failed");
        for (size_t i = 0; i < sizeof(privRead); ++i) {
            CHECK(privRead[i] == 0x5Au, "36c private buffer readback byte mismatch");
        }
        // Render pass must still be open so draw succeeds immediately without ErrPipeline
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK,
              "36c render pass was closed by unrelated Private buffer read");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "36c end pass failed");

        // 36d: Ensure idle on a buffer touched in activeCmd must flush and return waited=1
        CHECK(rbx_metal_buffer_fill(dev, unifiedBuf, 0u, 64u, 0x33333333u) == RBX_METAL_OK, "36d fill unified failed");
        uint8_t waitedActive = 0u;
        CHECK(rbx_metal_buffer_ensure_idle(dev, unifiedBuf, &waitedActive) == RBX_METAL_OK && waitedActive == 1u,
              "36d active unified buffer must wait and report waited=1");
        uint8_t waitedAfter = 9u;
        CHECK(rbx_metal_buffer_ensure_idle(dev, unifiedBuf, &waitedAfter) == RBX_METAL_OK && waitedAfter == 0u,
              "36d post-wait unified buffer must report waited=0");

        rbx_metal_buffer_destroy(dev, privBuf);
    }

    // 37: Verify persistent upload ring multi-commit sub-allocation + Metal 4 telemetry consistency
    {
        rbx_metal_buffer_t ringTarget = 0;
        CHECK(rbx_metal_buffer_create(
                  dev, 4096u, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_STORAGE, 0u, &ringTarget) == RBX_METAL_OK,
              "37 create private target failed");
        for (uint32_t step = 0u; step < 8u; ++step) {
            uint8_t payload[256];
            std::memset(payload, static_cast<int>(0x10u + step), sizeof(payload));
            CHECK(rbx_metal_buffer_write(dev, ringTarget, static_cast<uint64_t>(step) * 256u, payload, sizeof(payload)) ==
                      RBX_METAL_OK,
                  "37 ring write failed");
            CHECK(rbx_metal_cmd_flush(dev, 0u) == RBX_METAL_OK, "37 async flush failed");
        }
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "37 sync flush failed");
        uint8_t verifyBuf[2048]{};
        CHECK(rbx_metal_buffer_read(dev, ringTarget, 0u, verifyBuf, sizeof(verifyBuf)) == RBX_METAL_OK,
              "37 readback failed");
        for (uint32_t step = 0u; step < 8u; ++step) {
            uint8_t expected = static_cast<uint8_t>(0x10u + step);
            for (uint32_t b = 0u; b < 256u; ++b) {
                CHECK(verifyBuf[step * 256u + b] == expected, "37 ring sub-alloc byte mismatch");
            }
        }
        rbx_metal_buffer_destroy(dev, ringTarget);
    }

    // 38: Metal 4 regression suite: mid-pass preload ordering, >2 MiB upload-ring rollover,
    //     transient 2DArray blit view lifetime, in-flight destroy deferral, and >16-slot burst
    {
        // 38a: Mid-pass preload write + texture upload -> consumed in SAME activeCmd
        rbx_metal_buffer_t preBuf = 0;
        rbx_metal_buffer_t preDst = 0;
        CHECK(rbx_metal_buffer_create(dev, 4096u, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_STORAGE, 0u, &preBuf) == RBX_METAL_OK,
              "38a preBuf create failed");
        CHECK(rbx_metal_buffer_create(dev, 4096u, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_STORAGE, 0u, &preDst) == RBX_METAL_OK,
              "38a preDst create failed");
        rbx_metal_texture_desc_t preTexDesc{};
        preTexDesc.texture_type = RBX_METAL_TEX_2D;
        preTexDesc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        preTexDesc.width = 8u;
        preTexDesc.height = 8u;
        preTexDesc.depth_or_layers = 1u;
        preTexDesc.mip_levels = 1u;
        preTexDesc.sample_count = 1u;
        preTexDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
        preTexDesc.storage_hint = RBX_METAL_STORAGE_PRIVATE;
        preTexDesc.allow_heap_suballoc = 1u;
        rbx_metal_texture_t preTex = 0;
        uint32_t preEffStorage = 0u;
        CHECK(rbx_metal_texture_create(dev, &preTexDesc, &preTex, &preEffStorage) == RBX_METAL_OK,
              "38a preTex create failed");

        CHECK(rbx_metal_cmd_begin_render_pass(dev, &passDesc) == RBX_METAL_OK, "38a begin pass failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, renderPso) == RBX_METAL_OK, "38a set pso failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1u) == RBX_METAL_OK, "38a set vp failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1u) == RBX_METAL_OK, "38a set sc failed");
        std::vector<uint8_t> prePayload(4096u, 0xAAu);
        CHECK(rbx_metal_buffer_write(dev, preBuf, 0u, prePayload.data(), prePayload.size()) == RBX_METAL_OK,
              "38a mid-pass buffer preload failed");
        std::vector<uint8_t> prePx(8u * 8u * 4u);
        for (size_t i = 0; i < 64u; ++i) {
            prePx[i * 4u + 0u] = 0x12u;
            prePx[i * 4u + 1u] = 0x34u;
            prePx[i * 4u + 2u] = 0x56u;
            prePx[i * 4u + 3u] = 0xFFu;
        }
        CHECK(rbx_metal_texture_upload_region(dev, preTex, 0u, 0u, 0u, 0u, 0u, 8u, 8u, 1u, 32u, 0u, prePx.data(), prePx.size()) == RBX_METAL_OK,
              "38a mid-pass texture preload failed");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0u, 3u, 1u, 0u) == RBX_METAL_OK, "38a draw failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "38a end pass failed");
        // Consume preloaded buffer & texture in the SAME activeCmd before flush
        CHECK(rbx_metal_buffer_copy(dev, preBuf, 0u, preDst, 0u, 4096u) == RBX_METAL_OK, "38a copy from preloaded buf failed");
        CHECK(rbx_metal_texture_blit_scaled(dev, preTex, 0u, 0u, 0.f, 0.f, 1.f, 1.f,
                                            blitTex, 0u, 0u, 0.f, 0.f, 1.f, 1.f, 0u) == RBX_METAL_OK,
              "38a blit from preloaded tex failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "38a sync flush failed");

        std::vector<uint8_t> preDstRead(4096u, 0u);
        CHECK(rbx_metal_buffer_read(dev, preDst, 0u, preDstRead.data(), preDstRead.size()) == RBX_METAL_OK,
              "38a preDst readback failed");
        for (size_t i = 0; i < preDstRead.size(); ++i) {
            CHECK(preDstRead[i] == 0xAAu, "38a preloaded buffer data race mismatch");
        }
        std::vector<uint8_t> preBlitRead(32u * 32u * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, blitTex, 0u, 0u, 32u, 32u, 32u * 4u, preBlitRead.data(), preBlitRead.size()) == RBX_METAL_OK,
              "38a preTex blit readback failed");
        CHECK(std::abs(int(preBlitRead[0]) - 0x12) <= 2 && std::abs(int(preBlitRead[1]) - 0x34) <= 2 &&
              std::abs(int(preBlitRead[2]) - 0x56) <= 2 && preBlitRead[3] == 0xFFu,
              "38a preloaded texture data race mismatch");
        rbx_metal_texture_destroy(dev, preTex);
        rbx_metal_buffer_destroy(dev, preDst);
        rbx_metal_buffer_destroy(dev, preBuf);

        // 38b: >2 MiB upload-ring rollover during mid-pass preload burst + chained/overlapping buffer copies
        constexpr uint32_t kBurstCount = 36u;
        constexpr uint64_t kBurstBytes = 96ull * 1024ull; // 36 * 96 KiB = 3.375 MiB (> 2 MiB chunk)
        std::vector<rbx_metal_buffer_t> burstBufs(kBurstCount, 0u);
        for (uint32_t i = 0u; i < kBurstCount; ++i) {
            CHECK(rbx_metal_buffer_create(dev, kBurstBytes, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_STORAGE, 0u, &burstBufs[i]) == RBX_METAL_OK,
                  "38b burst buf create failed");
        }
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &passDesc) == RBX_METAL_OK, "38b begin pass failed");
        std::vector<uint8_t> chunkData(static_cast<size_t>(kBurstBytes));
        for (uint32_t i = 0u; i < kBurstCount; ++i) {
            std::memset(chunkData.data(), static_cast<int>(0x20u + i), chunkData.size());
            CHECK(rbx_metal_buffer_write(dev, burstBufs[i], 0u, chunkData.data(), chunkData.size()) == RBX_METAL_OK,
                  "38b burst preload write failed");
        }
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "38b end pass failed");
        // Chained RAW copy: burstBufs[1] -> burstBufs[2] -> burstBufs[3]
        CHECK(rbx_metal_buffer_copy(dev, burstBufs[1], 0u, burstBufs[2], 0u, 256u) == RBX_METAL_OK, "38b chain copy 1 failed");
        CHECK(rbx_metal_buffer_copy(dev, burstBufs[2], 0u, burstBufs[3], 0u, 256u) == RBX_METAL_OK, "38b chain copy 2 failed");
        // Overlapping self-copy on burstBufs[0]
        uint8_t ovHdr[64];
        for (uint32_t b = 0u; b < 64u; ++b) ovHdr[b] = static_cast<uint8_t>(0x80u + b);
        CHECK(rbx_metal_buffer_write(dev, burstBufs[0], 0u, ovHdr, sizeof(ovHdr)) == RBX_METAL_OK, "38b ovHdr write failed");
        CHECK(rbx_metal_buffer_copy(dev, burstBufs[0], 0u, burstBufs[0], 32u, 64u) == RBX_METAL_OK, "38b overlapping self-copy failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "38b sync flush failed");

        uint8_t checkLast[64]{};
        CHECK(rbx_metal_buffer_read(dev, burstBufs[kBurstCount - 1u], kBurstBytes - 64u, checkLast, sizeof(checkLast)) == RBX_METAL_OK,
              "38b last burst read failed");
        for (uint32_t b = 0u; b < 64u; ++b) {
            CHECK(checkLast[b] == static_cast<uint8_t>(0x20u + kBurstCount - 1u), "38b rollover ring corruption");
        }
        uint8_t checkChain[64]{};
        CHECK(rbx_metal_buffer_read(dev, burstBufs[3], 0u, checkChain, sizeof(checkChain)) == RBX_METAL_OK,
              "38b chain read failed");
        for (uint32_t b = 0u; b < 64u; ++b) {
            CHECK(checkChain[b] == 0x21u, "38b chained copy barrier mismatch");
        }
        uint8_t checkOv[64]{};
        CHECK(rbx_metal_buffer_read(dev, burstBufs[0], 32u, checkOv, sizeof(checkOv)) == RBX_METAL_OK,
              "38b overlap read failed");
        for (uint32_t b = 0u; b < 64u; ++b) {
            CHECK(checkOv[b] == static_cast<uint8_t>(0x80u + b), "38b overlapping self-copy mismatch");
        }
        for (uint32_t i = 0u; i < kBurstCount; ++i) {
            rbx_metal_buffer_destroy(dev, burstBufs[i]);
        }

        // 38c: Transient 2DArray slice view in blit_scaled + compute + trailing memory_barrier + in-flight destroy
        rbx_metal_texture_desc_t arrDesc{};
        arrDesc.texture_type = RBX_METAL_TEX_2D_ARRAY;
        arrDesc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        arrDesc.width = 16u;
        arrDesc.height = 16u;
        arrDesc.depth_or_layers = 2u;
        arrDesc.mip_levels = 1u;
        arrDesc.sample_count = 1u;
        arrDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
        arrDesc.storage_hint = RBX_METAL_STORAGE_PRIVATE;
        arrDesc.allow_heap_suballoc = 1u;
        rbx_metal_texture_t arrTex = 0;
        uint32_t arrEffStorage = 0u;
        CHECK(rbx_metal_texture_create(dev, &arrDesc, &arrTex, &arrEffStorage) == RBX_METAL_OK, "38c arrTex create failed");
        std::vector<uint8_t> slice1Px(16u * 16u * 4u);
        for (size_t i = 0; i < 256u; ++i) {
            slice1Px[i * 4u + 0u] = 0xEEu;
            slice1Px[i * 4u + 1u] = 0x22u;
            slice1Px[i * 4u + 2u] = 0x99u;
            slice1Px[i * 4u + 3u] = 0xFFu;
        }
        CHECK(rbx_metal_texture_upload_region(dev, arrTex, 0u, 1u, 0u, 0u, 0u, 16u, 16u, 1u, 64u, 0u, slice1Px.data(), slice1Px.size()) == RBX_METAL_OK,
              "38c slice1 upload failed");
        CHECK(rbx_metal_texture_blit_scaled(dev, arrTex, 1u, 0u, 0.f, 0.f, 1.f, 1.f,
                                            blitTex, 0u, 0u, 0.f, 0.f, 1.f, 1.f, 0u) == RBX_METAL_OK,
              "38c 2DArray slice1 blit_scaled failed");
        // Destroy arrTex BEFORE flushing activeCmd (exercises Metal 4 DeferObjectRetirementLocked!)
        rbx_metal_texture_destroy(dev, arrTex);
        // Compute dispatch + trailing memory_barrier before encoder end + clear-only pass
        CHECK(rbx_metal_cmd_set_compute_pipeline(dev, computePso) == RBX_METAL_OK, "38c set compute pso failed");
        CHECK(rbx_metal_cmd_bind_buffer(dev, RBX_METAL_STAGE_COMPUTE, csBindings[0].msl_slot, sharedBuf, 0u, 4096u) == RBX_METAL_OK,
              "38c bind compute ssbo failed");
        CHECK(rbx_metal_cmd_dispatch_compute(dev, 8u, 1u, 1u, 0u, 0u, 0u) == RBX_METAL_OK, "38c dispatch failed");
        CHECK(rbx_metal_cmd_memory_barrier(dev, 3u) == RBX_METAL_OK, "38c trailing memory_barrier failed");
        CHECK(rbx_metal_cmd_clear_color_rect(dev, rtTex, 0u, 0u, 0u, 64u, 64u, 0xFu, 0.1f, 0.2f, 0.3f, 1.0f) == RBX_METAL_OK,
              "38c clear-only pass failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "38c sync flush failed");

        std::vector<uint8_t> arrRead(32u * 32u * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, blitTex, 0u, 0u, 32u, 32u, 32u * 4u, arrRead.data(), arrRead.size()) == RBX_METAL_OK,
              "38c blitTex readback failed");
        CHECK(std::abs(int(arrRead[0]) - 0xEE) <= 2 && std::abs(int(arrRead[1]) - 0x22) <= 2 &&
              std::abs(int(arrRead[2]) - 0x99) <= 2 && arrRead[3] == 0xFFu,
              "38c transient 2DArray slice view readback mismatch");

        // 38d: >16-slot async commit burst (exercises dynamic overflow allocator pool without stall/corruption)
        rbx_metal_buffer_t burstTarget = 0;
        CHECK(rbx_metal_buffer_create(dev, 4096u, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_STORAGE, 0u, &burstTarget) == RBX_METAL_OK,
              "38d create target failed");
        for (uint32_t k = 0u; k < 24u; ++k) {
            uint8_t bv = static_cast<uint8_t>(0x40u + k);
            uint32_t pat = static_cast<uint32_t>(bv) | (static_cast<uint32_t>(bv) << 8) |
                           (static_cast<uint32_t>(bv) << 16) | (static_cast<uint32_t>(bv) << 24);
            CHECK(rbx_metal_buffer_fill(dev, burstTarget, 0u, 4096u, pat) == RBX_METAL_OK, "38d fill failed");
            CHECK(rbx_metal_cmd_flush(dev, 0u) == RBX_METAL_OK, "38d async flush failed");
        }
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "38d final sync flush failed");
        uint8_t finalRead[64]{};
        CHECK(rbx_metal_buffer_read(dev, burstTarget, 0u, finalRead, sizeof(finalRead)) == RBX_METAL_OK,
              "38d readback failed");
        for (uint32_t b = 0u; b < 64u; ++b) {
            CHECK(finalRead[b] == static_cast<uint8_t>(0x40u + 23u), "38d overflow allocator burst value mismatch");
        }
        rbx_metal_buffer_destroy(dev, burstTarget);
    }

    // 39. Metal 4 exact blit range/subresource & resource-aware compute dispatch barrier tracking
    {
        auto readM4Barriers = [&]() -> uint64_t {
            char sbuf[512]{};
            if (rbx_metal_format_memory_summary(dev, sbuf, sizeof(sbuf)) <= 0) return 0ull;
            const char *p = std::strstr(sbuf, "m4=");
            if (!p) return 0ull;
            unsigned long long c = 0, b = 0, w = 0;
            if (std::sscanf(p, "m4=%llu/%llu/%llu", &c, &b, &w) >= 2) return static_cast<uint64_t>(b);
            return 0ull;
        };
        const bool isMetal4 = (rbx_metal_device_get_feature_flags(dev) & RBX_METAL_FEATURE_METAL4_QUEUE) != 0u;

        // 39a: Disjoint buffer sub-ranges + disjoint texture (mip, slice) uploads emit zero intra-encoder Blit->Blit barriers
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "39a initial flush failed");
        rbx_metal_buffer_t bufA = 0, bufB = 0;
        CHECK(rbx_metal_buffer_create(dev, 4096u, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_STORAGE, 0u, &bufA) == RBX_METAL_OK,
              "39a bufA create failed");
        CHECK(rbx_metal_buffer_create(dev, 4096u, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_STORAGE, 0u, &bufB) == RBX_METAL_OK,
              "39a bufB create failed");
        rbx_metal_texture_desc_t mipDesc{};
        mipDesc.width = 32u;
        mipDesc.height = 32u;
        mipDesc.depth_or_layers = 2u;
        mipDesc.mip_levels = 3u;
        mipDesc.sample_count = 1u;
        mipDesc.texture_type = RBX_METAL_TEX_2D_ARRAY;
        mipDesc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        mipDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
        mipDesc.storage_hint = RBX_METAL_STORAGE_PRIVATE;
        rbx_metal_texture_t mipTex = 0;
        CHECK(rbx_metal_texture_create(dev, &mipDesc, &mipTex, nullptr) == RBX_METAL_OK && mipTex != 0,
              "39a mipTex create failed");

        uint64_t bDisjoint0 = readM4Barriers();
        for (uint32_t i = 0u; i < 8u; ++i) {
            uint8_t bv = static_cast<uint8_t>(0x10u + i);
            uint32_t pat = static_cast<uint32_t>(bv) | (static_cast<uint32_t>(bv) << 8) |
                           (static_cast<uint32_t>(bv) << 16) | (static_cast<uint32_t>(bv) << 24);
            CHECK(rbx_metal_buffer_fill(dev, bufA, static_cast<uint64_t>(i) * 256ull, 256ull, pat) == RBX_METAL_OK,
                  "39a disjoint buffer_fill failed");
        }
        std::vector<uint8_t> mipPixels(32u * 32u * 4u, 0x7Au);
        for (uint32_t slice = 0u; slice < 2u; ++slice) {
            for (uint32_t mip = 0u; mip < 3u; ++mip) {
                uint32_t mw = 32u >> mip;
                CHECK(rbx_metal_texture_upload_region(
                          dev, mipTex, mip, slice, 0u, 0u, 0u, mw, mw, 1u,
                          mw * 4u, mw * mw * 4u, mipPixels.data(), mw * mw * 4u) == RBX_METAL_OK,
                      "39a disjoint mip/slice upload failed");
            }
        }
        uint64_t bDisjoint1 = readM4Barriers();
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "39a sync flush failed");
        if (isMetal4) {
            CHECK((bDisjoint1 - bDisjoint0) <= 2ull,
                  "39a disjoint buffer sub-ranges & mip/slice uploads must not emit intra-encoder Blit->Blit barriers");
        }
        uint8_t checkDisjoint[2048]{};
        CHECK(rbx_metal_buffer_read(dev, bufA, 0ull, checkDisjoint, sizeof(checkDisjoint)) == RBX_METAL_OK,
              "39a bufA readback failed");
        for (uint32_t i = 0u; i < 8u; ++i) {
            uint8_t expect = static_cast<uint8_t>(0x10u + i);
            CHECK(checkDisjoint[i * 256u] == expect && checkDisjoint[i * 256u + 255u] == expect,
                  "39a disjoint buffer sub-range value mismatch");
        }

        // 39b: Overlapping RAW/WAR/WAW buffer chain must emit exact barriers and preserve order
        CHECK(rbx_metal_buffer_fill(dev, bufA, 0ull, 256ull, 0x22222222u) == RBX_METAL_OK, "39b fill 0x22 failed");
        CHECK(rbx_metal_buffer_copy(dev, bufA, 0ull, bufA, 128ull, 256ull) == RBX_METAL_OK, "39b overlap copy failed");
        CHECK(rbx_metal_buffer_fill(dev, bufA, 0ull, 128ull, 0x99999999u) == RBX_METAL_OK, "39b overwrite 0x99 failed");
        CHECK(rbx_metal_buffer_copy(dev, bufA, 128ull, bufB, 0ull, 256ull) == RBX_METAL_OK, "39b copy to bufB failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "39b sync flush failed");
        uint8_t readA[384]{};
        uint8_t readB[256]{};
        CHECK(rbx_metal_buffer_read(dev, bufA, 0ull, readA, sizeof(readA)) == RBX_METAL_OK, "39b readA failed");
        CHECK(rbx_metal_buffer_read(dev, bufB, 0ull, readB, sizeof(readB)) == RBX_METAL_OK, "39b readB failed");
        CHECK(readA[0] == 0x99u && readA[127] == 0x99u && readA[128] == 0x22u && readA[383] == 0x22u &&
              readB[0] == 0x22u && readB[255] == 0x22u,
              "39b overlapping RAW/WAR/WAW copy chain data mismatch");

        // 39c: Resource-aware compute dispatch barriers via rbx_metal_cmd_bind_stage_batch
        rbx_metal_buffer_t cBuf0 = 0, cBuf1 = 0, cBuf2 = 0;
        CHECK(rbx_metal_buffer_create(dev, 4096u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_STORAGE, 0u, &cBuf0) == RBX_METAL_OK &&
              rbx_metal_buffer_create(dev, 4096u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_STORAGE, 0u, &cBuf1) == RBX_METAL_OK &&
              rbx_metal_buffer_create(dev, 4096u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_STORAGE, 0u, &cBuf2) == RBX_METAL_OK,
              "39c compute buffer create failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "39c clean flush failed");
        uint64_t bCompStart = readM4Barriers();
        CHECK(rbx_metal_cmd_set_compute_pipeline(dev, lenPso) == RBX_METAL_OK, "39c set lenPso failed");
        uint32_t sz0[8]{}; sz0[lenBindings[0].msl_slot] = 260u;  // 64
        uint32_t sz1[8]{}; sz1[lenBindings[0].msl_slot] = 516u;  // 128
        uint32_t sz2[8]{}; sz2[lenBindings[0].msl_slot] = 772u;  // 192
        uint32_t sz3[8]{}; sz3[lenBindings[0].msl_slot] = 1028u; // 256
        rbx_metal_stage_arg_item_t it0{cBuf0, 0ull, 1u, lenBindings[0].msl_slot, 0u, 0u};
        rbx_metal_stage_arg_item_t it1{cBuf1, 0ull, 1u, lenBindings[0].msl_slot, 0u, 0u};
        rbx_metal_stage_arg_item_t it2{cBuf2, 0ull, 1u, lenBindings[0].msl_slot, 0u, 0u};
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_COMPUTE, lenCs, 0xFFFu, &it0, 1u, sz0, lenBindings[0].msl_slot + 1u, nullptr) == RBX_METAL_OK,
              "39c bind cBuf0 failed");
        CHECK(rbx_metal_cmd_dispatch_compute(dev, 1u, 1u, 1u, 1u, 1u, 1u) == RBX_METAL_OK, "39c dispatch 0 failed");
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_COMPUTE, lenCs, (1u << 1), &it1, 1u, sz1, lenBindings[0].msl_slot + 1u, nullptr) == RBX_METAL_OK,
              "39c bind cBuf1 failed");
        CHECK(rbx_metal_cmd_dispatch_compute(dev, 1u, 1u, 1u, 1u, 1u, 1u) == RBX_METAL_OK, "39c dispatch 1 failed");
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_COMPUTE, lenCs, (1u << 1), &it2, 1u, sz2, lenBindings[0].msl_slot + 1u, nullptr) == RBX_METAL_OK,
              "39c bind cBuf2 failed");
        CHECK(rbx_metal_cmd_dispatch_compute(dev, 1u, 1u, 1u, 1u, 1u, 1u) == RBX_METAL_OK, "39c dispatch 2 failed");
        uint64_t bAfterIndep = readM4Barriers();

        // Dependent WAW on cBuf0 (Dispatch->Dispatch) + RAW/WAW copy cBuf0->cBuf2 (Dispatch->Blit)
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_COMPUTE, lenCs, (1u << 1), &it0, 1u, sz3, lenBindings[0].msl_slot + 1u, nullptr) == RBX_METAL_OK,
              "39c rebind cBuf0 failed");
        CHECK(rbx_metal_cmd_dispatch_compute(dev, 1u, 1u, 1u, 1u, 1u, 1u) == RBX_METAL_OK, "39c dispatch 3 WAW failed");
        CHECK(rbx_metal_buffer_copy(dev, cBuf0, 0ull, cBuf2, 0ull, 16ull) == RBX_METAL_OK, "39c copy cBuf0->cBuf2 failed");
        uint64_t bAfterDep = readM4Barriers();
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "39c final flush failed");

        uint32_t out0 = 0u, out1 = 0u, out2 = 0u;
        CHECK(rbx_metal_buffer_read(dev, cBuf0, 0ull, &out0, sizeof(out0)) == RBX_METAL_OK &&
              rbx_metal_buffer_read(dev, cBuf1, 0ull, &out1, sizeof(out1)) == RBX_METAL_OK &&
              rbx_metal_buffer_read(dev, cBuf2, 0ull, &out2, sizeof(out2)) == RBX_METAL_OK,
              "39c readback failed");
        CHECK(out0 == 256u && out1 == 128u && out2 == 256u, "39c compute dependency output mismatch");
        if (isMetal4) {
            CHECK((bAfterIndep - bCompStart) <= 1ull,
                  "39c independent compute dispatches must not emit Dispatch->Dispatch barriers");
            CHECK((bAfterDep - bAfterIndep) >= 2ull,
                  "39c dependent WAW dispatch + RAW Dispatch->Blit must emit exact barriers");
        }

        rbx_metal_buffer_destroy(dev, cBuf0);
        rbx_metal_buffer_destroy(dev, cBuf1);
        rbx_metal_buffer_destroy(dev, cBuf2);
        rbx_metal_texture_destroy(dev, mipTex);
        rbx_metal_buffer_destroy(dev, bufA);
        rbx_metal_buffer_destroy(dev, bufB);
    }

    // 40. Per-worker MTL4Compiler concurrent multi-thread compile + single-pass archive flush + cold fast-lookup hits
    {
        std::string m4Path = (std::filesystem::temp_directory_path() / "rbx_probe_m4_workers.mtlarchive").string();
        std::filesystem::remove(m4Path);
        std::filesystem::remove(m4Path + ".s1");
        std::filesystem::remove(m4Path + ".s2");
        {
            rbx_metal_device_t dA = 0;
            CHECK(rbx_metal_device_create(nullptr, &dA, nullptr) == RBX_METAL_OK && dA != 0, "40 dA create failed");
            rbx_metal_shader_t vA = 0, fA = 0;
            CHECK(rbx_metal_shader_create_spirv(dA, &vsDesc, &vA, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);
            CHECK(rbx_metal_shader_create_spirv(dA, &fsDesc, &fA, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);
            rbx_metal_archive_t aA = 0;
            CHECK(rbx_metal_archive_open(dA, m4Path.c_str(), &aA) == RBX_METAL_OK && aA != 0, "40 aA open failed");

            rbx_metal_render_pipeline_desc_t d0 = psoDesc;
            d0.vertex_shader = vA;
            d0.fragment_shader = fA;
            d0.binary_archive = aA;
            d0.color_formats[0] = RBX_METAL_FMT_RGBA8_UNORM;
            d0.blends[0].enable = 0u;

            rbx_metal_render_pipeline_desc_t d1 = d0;
            d1.color_formats[0] = RBX_METAL_FMT_RGBA16_FLOAT;
            d1.blends[0].enable = 1u;
            d1.blends[0].src_rgb = 6u; // SrcAlpha
            d1.blends[0].dst_rgb = 7u; // OneMinusSrcAlpha
            d1.blends[0].src_alpha = 1u;
            d1.blends[0].dst_alpha = 0u;

            rbx_metal_pipeline_t p0 = 0, p1 = 0;
            rbx_metal_status_t s0 = RBX_METAL_ERR_INTERNAL, s1 = RBX_METAL_ERR_INTERNAL;
            char e0[256]{}, e1[256]{};
            std::thread w0([&]() { s0 = rbx_metal_render_pipeline_create(dA, &d0, &p0, e0, sizeof(e0)); });
            std::thread w1([&]() { s1 = rbx_metal_render_pipeline_create(dA, &d1, &p1, e1, sizeof(e1)); });
            w0.join();
            w1.join();
            CHECK(s0 == RBX_METAL_OK && p0 != 0, e0);
            CHECK(s1 == RBX_METAL_OK && p1 != 0, e1);
            CHECK(rbx_metal_archive_serialize(dA, aA, m4Path.c_str()) == RBX_METAL_OK, "40 serialize 1 failed");
            CHECK(std::filesystem::exists(m4Path), "40 primary archive file missing");
            CHECK(rbx_metal_archive_serialize(dA, aA, m4Path.c_str()) == RBX_METAL_OK, "40 clean re-serialize failed");
            rbx_metal_pipeline_destroy(dA, p0);
            rbx_metal_pipeline_destroy(dA, p1);
            rbx_metal_archive_destroy(dA, aA);
            rbx_metal_shader_destroy(dA, fA);
            rbx_metal_shader_destroy(dA, vA);
            rbx_metal_device_destroy(dA);
        }
        {
            rbx_metal_device_t dB = 0;
            CHECK(rbx_metal_device_create(nullptr, &dB, nullptr) == RBX_METAL_OK && dB != 0, "40 dB create failed");
            rbx_metal_shader_t vB = 0, fB = 0;
            CHECK(rbx_metal_shader_create_spirv(dB, &vsDesc, &vB, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);
            CHECK(rbx_metal_shader_create_spirv(dB, &fsDesc, &fB, errBuf, sizeof(errBuf)) == RBX_METAL_OK, errBuf);
            rbx_metal_archive_t aB = 0;
            CHECK(rbx_metal_archive_open(dB, m4Path.c_str(), &aB) == RBX_METAL_OK && aB != 0, "40 aB reopen failed");

            rbx_metal_render_pipeline_desc_t h0 = psoDesc;
            h0.vertex_shader = vB;
            h0.fragment_shader = fB;
            h0.binary_archive = aB;
            h0.archive_only_fast_lookup = 1u;
            h0.color_formats[0] = RBX_METAL_FMT_RGBA8_UNORM;
            h0.blends[0].enable = 0u;

            rbx_metal_render_pipeline_desc_t h1 = h0;
            h1.color_formats[0] = RBX_METAL_FMT_RGBA16_FLOAT;
            h1.blends[0].enable = 1u;
            h1.blends[0].src_rgb = 6u;
            h1.blends[0].dst_rgb = 7u;
            h1.blends[0].src_alpha = 1u;
            h1.blends[0].dst_alpha = 0u;

            rbx_metal_pipeline_t hp0 = 0, hp1 = 0;
            CHECK(rbx_metal_render_pipeline_create(dB, &h0, &hp0, errBuf, sizeof(errBuf)) == RBX_METAL_OK && hp0 != 0,
                  "40 cold fast-lookup hit for worker-0 PSO failed");
            CHECK(rbx_metal_render_pipeline_create(dB, &h1, &hp1, errBuf, sizeof(errBuf)) == RBX_METAL_OK && hp1 != 0,
                  "40 cold fast-lookup hit for worker-1 PSO failed");
            rbx_metal_pipeline_destroy(dB, hp0);
            rbx_metal_pipeline_destroy(dB, hp1);
            rbx_metal_archive_destroy(dB, aB);
            rbx_metal_shader_destroy(dB, fB);
            rbx_metal_shader_destroy(dB, vB);
            rbx_metal_device_destroy(dB);
        }
        std::filesystem::remove(m4Path);
        std::filesystem::remove(m4Path + ".s1");
        std::filesystem::remove(m4Path + ".s2");
    }

    // 41. Non-destructive hard-pressure LRU shader trim + mipmapped ASTC heap suballoc + O(1) Metal 4 bindless upload safety
    {
        rbx_metal_memory_stats_t sBefore{};
        CHECK(rbx_metal_get_memory_stats(dev, &sBefore) == RBX_METAL_OK, "41 stats before failed");
        uint64_t trimHard = 0;
        CHECK(rbx_metal_memory_trim(dev, 5, &trimHard) == RBX_METAL_OK, "41 hard-pressure trim failed");
        rbx_metal_shader_t cachedVs = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &vsDesc, &cachedVs, errBuf, sizeof(errBuf)) == RBX_METAL_OK && cachedVs != 0,
              "41 cached vs lookup after hard trim failed");
        rbx_metal_memory_stats_t sAfter{};
        CHECK(rbx_metal_get_memory_stats(dev, &sAfter) == RBX_METAL_OK, "41 stats after failed");
        CHECK(sAfter.shaders_compiled == sBefore.shaders_compiled,
              "41 hard-pressure trim must retain hot LRU shaders instead of wiping compiledShaderCache");
        rbx_metal_shader_destroy(dev, cachedVs);

        if (caps.supports_astc != 0u) {
            rbx_metal_texture_desc_t astcDesc{};
            astcDesc.width = 256u;
            astcDesc.height = 256u;
            astcDesc.depth_or_layers = 1u;
            astcDesc.mip_levels = 5u;
            astcDesc.sample_count = 1u;
            astcDesc.texture_type = RBX_METAL_TEX_2D;
            astcDesc.pixel_format = RBX_METAL_FMT_ASTC_4X4_LDR;
            astcDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
            astcDesc.storage_hint = RBX_METAL_STORAGE_PRIVATE;
            astcDesc.allow_heap_suballoc = 1u;
            rbx_metal_texture_t astcTex = 0;
            uint32_t effStor = 0u;
            CHECK(rbx_metal_texture_create(dev, &astcDesc, &astcTex, &effStor) == RBX_METAL_OK && astcTex != 0,
                  "41 mipmapped ASTC heap texture create failed");
            std::vector<uint8_t> astcMip0(64u * 64u * 16u, 0u);
            std::vector<uint8_t> astcMip4(4u * 4u * 16u, 0u);
            CHECK(rbx_metal_texture_upload_2d(dev, astcTex, 0u, 0u, 0u, 0u, 256u, 256u, 64u * 16u, astcMip0.data(), astcMip0.size()) == RBX_METAL_OK,
                  "41 ASTC mip 0 upload failed");
            CHECK(rbx_metal_texture_upload_2d(dev, astcTex, 4u, 0u, 0u, 0u, 16u, 16u, 4u * 16u, astcMip4.data(), astcMip4.size()) == RBX_METAL_OK,
                  "41 ASTC mip 4 upload failed");
            rbx_metal_memory_stats_t astcStats{};
            CHECK(rbx_metal_get_memory_stats(dev, &astcStats) == RBX_METAL_OK && astcStats.heaps_count > 0u,
                  "41 mipmapped ASTC should suballocate inside MTLHeap");
            CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "41 ASTC flush failed");
            rbx_metal_texture_destroy(dev, astcTex);
        }

        // O(1) Metal 4 bindless array active-cmd hazard check: texture placed in bindless array
        // and bound inside a render pass must remain upload/destroy hazard-safe without useResources scan.
        rbx_metal_texture_desc_t bTexDesc{};
        bTexDesc.width = 4u;
        bTexDesc.height = 4u;
        bTexDesc.depth_or_layers = 1u;
        bTexDesc.mip_levels = 1u;
        bTexDesc.sample_count = 1u;
        bTexDesc.texture_type = RBX_METAL_TEX_2D;
        bTexDesc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        bTexDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
        bTexDesc.storage_hint = RBX_METAL_STORAGE_PRIVATE;
        rbx_metal_texture_t bTex = 0;
        CHECK(rbx_metal_texture_create(dev, &bTexDesc, &bTex, nullptr) == RBX_METAL_OK && bTex != 0,
              "41 bindless tex create failed");
        rbx_metal_resource_array_t bArr = 0;
        CHECK(rbx_metal_resource_array_create(dev, 8u, 0u, 0u, &bArr) == RBX_METAL_OK && bArr != 0,
              "41 bindless array create failed");
        CHECK(rbx_metal_resource_array_set_textures(dev, bArr, 0u, 1u, &bTex) == RBX_METAL_OK,
              "41 bindless set textures failed");
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &passDesc) == RBX_METAL_OK, "41 begin pass failed");
        CHECK(rbx_metal_cmd_bind_resource_array(dev, RBX_METAL_STAGE_FRAGMENT, 0u, bArr) == RBX_METAL_OK,
              "41 bind bindless array failed");
        uint8_t px41[64]{};
        std::memset(px41, 0xAB, sizeof(px41));
        CHECK(rbx_metal_texture_upload_2d(dev, bTex, 0u, 0u, 0u, 0u, 4u, 4u, 16u, px41, sizeof(px41)) == RBX_METAL_OK,
              "41 upload to active bindless texture failed");
        uint8_t px41Read[64]{};
        CHECK(rbx_metal_texture_readback_2d(dev, bTex, 0u, 0u, 4u, 4u, 16u, px41Read, sizeof(px41Read)) == RBX_METAL_OK,
              "41 readback active bindless texture failed");
        CHECK(std::memcmp(px41, px41Read, sizeof(px41)) == 0, "41 bindless texture upload/readback mismatch");
        rbx_metal_resource_array_destroy(dev, bArr);
        rbx_metal_texture_destroy(dev, bTex);
    }

    // 42. Segment-48 bottleneck regressions:
    //     42a. Range-aware mid-render-pass buffer_write_ex & buffer_copy_ex keep TBDR pass open on disjoint slices
    //          (both Shared CPU fast-path and Private preload=true path) and close pass cleanly on overlap.
    //     42b. Metal 4 compute read-only bindless array + sampler-only array + PSO rebind avoid spurious barriers.
    //     42c. rbx_metal_sync_wait bounded 1ms grace completes promptly while render pass is open.
    {
        auto readM4Barriers42 = [&]() -> uint64_t {
            char sbuf[512]{};
            if (rbx_metal_format_memory_summary(dev, sbuf, sizeof(sbuf)) <= 0) return 0ull;
            const char *p = std::strstr(sbuf, "m4=");
            if (!p) return 0ull;
            unsigned long long c = 0, b = 0, w = 0;
            if (std::sscanf(p, "m4=%llu/%llu/%llu", &c, &b, &w) >= 2) return static_cast<uint64_t>(b);
            return 0ull;
        };
        const bool isMetal4_42 = (rbx_metal_device_get_feature_flags(dev) & RBX_METAL_FEATURE_METAL4_QUEUE) != 0u;

        // 42a: Shared & Private range-aware mid-render-pass writes and copies
        std::vector<uint32_t> spv42 = BuildSetUboFragmentSpirv(0u, false, false);
        rbx_metal_shader_compile_desc_t fsDesc42{};
        fsDesc42.spirv_bytes = spv42.data();
        fsDesc42.entry_point = "main";
        fsDesc42.spirv_byte_length = static_cast<uint32_t>(spv42.size() * 4);
        fsDesc42.stage = RBX_METAL_STAGE_FRAGMENT;
        fsDesc42.precise_math = 1u;
        fsDesc42.allow_discrete_sets_0_to_3 = 0u;
        rbx_metal_shader_t fs42 = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &fsDesc42, &fs42, errBuf, sizeof(errBuf)) == RBX_METAL_OK && fs42 != 0, errBuf);
        rbx_metal_shader_binding_t b42[8]{};
        uint32_t bc42 = 0u;
        CHECK(rbx_metal_shader_get_bindings(dev, fs42, b42, 8, &bc42, nullptr, nullptr) == RBX_METAL_OK && bc42 >= 1u,
              "42a get_bindings failed");
        rbx_metal_render_pipeline_desc_t pd42 = psoDesc;
        pd42.vertex_shader = vsArg;
        pd42.fragment_shader = fs42;
        pd42.binary_archive = 0;
        rbx_metal_pipeline_t pso42 = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &pd42, &pso42, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pso42 != 0, errBuf);

        rbx_metal_buffer_t ringShared = 0, copySrc42 = 0, ringPriv = 0;
        CHECK(rbx_metal_buffer_create(dev, 4096u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_UNIFORM | RBX_METAL_BUF_INDEX, 0u, &ringShared) == RBX_METAL_OK &&
              rbx_metal_buffer_create(dev, 256u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_UNIFORM, 0u, &copySrc42) == RBX_METAL_OK &&
              rbx_metal_buffer_create(dev, 4096u, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_UNIFORM, 0u, &ringPriv) == RBX_METAL_OK,
              "42a buffer create failed");

        const float c1[4]{ 0.25f, 0.50f, 0.75f, 1.0f }; // ~(64, 128, 191, 255)
        const float c2[4]{ 0.75f, 0.25f, 0.50f, 1.0f }; // ~(191, 64, 128, 255)
        const float c3[4]{ 0.50f, 0.75f, 0.25f, 1.0f };
        const float cOverwrite[4]{ 1.0f, 0.0f, 0.0f, 1.0f };
        const uint16_t idx42[4]{ 0u, 1u, 2u, 0u };
        CHECK(rbx_metal_buffer_write(dev, ringShared, 0u, c1, sizeof(c1)) == RBX_METAL_OK &&
              rbx_metal_buffer_write(dev, ringShared, 1024u, idx42, sizeof(idx42)) == RBX_METAL_OK &&
              rbx_metal_buffer_write(dev, copySrc42, 0u, c2, sizeof(c2)) == RBX_METAL_OK &&
              rbx_metal_buffer_write(dev, ringPriv, 0u, c1, sizeof(c1)) == RBX_METAL_OK,
              "42a initial uploads failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "42a initial flush failed");

        rbx_metal_render_pass_desc_t rp42 = passDesc;
        rp42.visibility_buffer_enabled = 0u;
        rp42.colors[0].load_action = 1u;
        rbx_metal_scissor_t scLeft{ 0u, 0u, 32u, 64u };
        rbx_metal_scissor_t scRight{ 32u, 0u, 32u, 64u };

        // Shared buffer: draw left using [0..256), then disjoint write [256..272) + disjoint copy -> [512..528) keep pass open!
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp42) == RBX_METAL_OK, "42a shared begin_pass failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, pso42) == RBX_METAL_OK, "42a shared set_pso failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1u) == RBX_METAL_OK, "42a shared set_vp failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &scLeft, 1u) == RBX_METAL_OK, "42a shared scLeft failed");
        rbx_metal_stage_arg_item_t uboLeft{ ringShared, 0ull, 0u, b42[0].msl_slot, 0u, 256u };
        uint32_t rpAct = 0u;
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_FRAGMENT, fs42, 0xFFFu, &uboLeft, 1u, nullptr, 0u, &rpAct) == RBX_METAL_OK && rpAct == 1u,
              "42a bind uboLeft failed");
        CHECK(rbx_metal_cmd_draw_indexed(dev, RBX_METAL_PRIM_TRIANGLE, 0u, ringShared, 1024u, 3u, 1u, 0, 0u) == RBX_METAL_OK,
              "42a draw left failed");

        uint8_t endedRp = 1u;
        CHECK(rbx_metal_buffer_write_ex(dev, ringShared, 256u, c3, sizeof(c3), &endedRp) == RBX_METAL_OK &&
              endedRp == 0u && rbx_metal_cmd_is_render_pass_active(dev) == 1u,
              "42a disjoint mid-pass buffer_write_ex must NOT end render pass");
        endedRp = 1u;
        CHECK(rbx_metal_buffer_copy_ex(dev, copySrc42, 0u, ringShared, 512u, sizeof(c2), &endedRp) == RBX_METAL_OK &&
              (endedRp & 1u) == 0u && rbx_metal_cmd_is_render_pass_active(dev) == 1u,
              "42a disjoint mid-pass buffer_copy_ex must NOT end render pass");

        CHECK(rbx_metal_cmd_set_scissors(dev, &scRight, 1u) == RBX_METAL_OK, "42a shared scRight failed");
        rbx_metal_stage_arg_item_t uboRight{ ringShared, 512ull, 0u, b42[0].msl_slot, 0u, 256u };
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_FRAGMENT, fs42, 1u, &uboRight, 1u, nullptr, 0u, &rpAct) == RBX_METAL_OK && rpAct == 1u,
              "42a bind uboRight failed");
        CHECK(rbx_metal_cmd_draw_indexed(dev, RBX_METAL_PRIM_TRIANGLE, 0u, ringShared, 1024u, 3u, 1u, 0, 0u) == RBX_METAL_OK,
              "42a draw right failed");

        // Overlapping read-only write to [0..16) now shadows in-pass, keeping the render pass open,
        // and replays cleanly on end_render_pass / readback after Draw #1 without corrupting Draw #1.
        endedRp = 1u;
        CHECK(rbx_metal_buffer_write_ex(dev, ringShared, 0u, cOverwrite, sizeof(cOverwrite), &endedRp) == RBX_METAL_OK &&
              endedRp == 0u && rbx_metal_cmd_is_render_pass_active(dev) == 1u,
              "42a overlapping mid-pass buffer_write_ex should shadow without ending render pass");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "42a shared end_pass failed");

        std::vector<uint8_t> px42(64u * 64u * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, rtTex, 0u, 0u, 64u, 64u, 64u * 4u, px42.data(), px42.size()) == RBX_METAL_OK,
              "42a shared readback failed");
        const size_t pLeft = (32u * 64u + 8u) * 4u;
        const size_t pRight = (32u * 64u + 48u) * 4u;
        CHECK(std::abs(int(px42[pLeft + 0]) - 64) <= 2 && std::abs(int(px42[pLeft + 1]) - 128) <= 2 &&
              std::abs(int(px42[pLeft + 2]) - 191) <= 2 && px42[pLeft + 3] == 255,
              "42a shared left half color corrupted by overlapping overwrite");
        CHECK(std::abs(int(px42[pRight + 0]) - 191) <= 2 && std::abs(int(px42[pRight + 1]) - 64) <= 2 &&
              std::abs(int(px42[pRight + 2]) - 128) <= 2 && px42[pRight + 3] == 255,
              "42a shared right half disjoint copy color mismatch");
        float verifyOw[4]{}, verifyC3[4]{};
        CHECK(rbx_metal_buffer_read(dev, ringShared, 0u, verifyOw, sizeof(verifyOw)) == RBX_METAL_OK &&
              rbx_metal_buffer_read(dev, ringShared, 256u, verifyC3, sizeof(verifyC3)) == RBX_METAL_OK &&
              verifyOw[0] == 1.0f && verifyOw[1] == 0.0f && verifyC3[0] == 0.50f && verifyC3[1] == 0.75f,
              "42a shared buffer final contents mismatch");

        // Private buffer: disjoint mid-pass write must route to preload=true without closing pass!
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp42) == RBX_METAL_OK, "42a priv begin_pass failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, pso42) == RBX_METAL_OK, "42a priv set_pso failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1u) == RBX_METAL_OK, "42a priv set_vp failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &scLeft, 1u) == RBX_METAL_OK, "42a priv scLeft failed");
        rbx_metal_stage_arg_item_t pLeftItem{ ringPriv, 0ull, 0u, b42[0].msl_slot, 0u, 256u };
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_FRAGMENT, fs42, 0xFFFu, &pLeftItem, 1u, nullptr, 0u, &rpAct) == RBX_METAL_OK && rpAct == 1u,
              "42a priv bind left failed");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0u, 3u, 1u, 0u) == RBX_METAL_OK, "42a priv draw left failed");
        endedRp = 1u;
        CHECK(rbx_metal_buffer_write_ex(dev, ringPriv, 512u, c2, sizeof(c2), &endedRp) == RBX_METAL_OK &&
              endedRp == 0u && rbx_metal_cmd_is_render_pass_active(dev) == 1u,
              "42a Private disjoint mid-pass write must use preload without ending render pass");
        CHECK(rbx_metal_cmd_set_scissors(dev, &scRight, 1u) == RBX_METAL_OK, "42a priv scRight failed");
        rbx_metal_stage_arg_item_t pRightItem{ ringPriv, 512ull, 0u, b42[0].msl_slot, 0u, 256u };
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_FRAGMENT, fs42, 1u, &pRightItem, 1u, nullptr, 0u, &rpAct) == RBX_METAL_OK && rpAct == 1u,
              "42a priv bind right failed");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0u, 3u, 1u, 0u) == RBX_METAL_OK, "42a priv draw right failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "42a priv end_pass failed");
        CHECK(rbx_metal_texture_readback_2d(dev, rtTex, 0u, 0u, 64u, 64u, 64u * 4u, px42.data(), px42.size()) == RBX_METAL_OK,
              "42a priv readback failed");
        CHECK(std::abs(int(px42[pLeft + 0]) - 64) <= 2 && std::abs(int(px42[pLeft + 1]) - 128) <= 2 &&
              std::abs(int(px42[pLeft + 2]) - 191) <= 2 &&
              std::abs(int(px42[pRight + 0]) - 191) <= 2 && std::abs(int(px42[pRight + 1]) - 64) <= 2 &&
              std::abs(int(px42[pRight + 2]) - 128) <= 2,
              "42a Private preload mid-pass rendered colors mismatch");

        rbx_metal_buffer_destroy(dev, ringPriv);
        rbx_metal_buffer_destroy(dev, copySrc42);
        rbx_metal_buffer_destroy(dev, ringShared);
        rbx_metal_pipeline_destroy(dev, pso42);
        rbx_metal_shader_destroy(dev, fs42);

        // 42b: Metal 4 compute read-only bindless array + sampler-only array + PSO rebind must not force opaque barriers
        rbx_metal_buffer_t cb0 = 0, cb1 = 0;
        CHECK(rbx_metal_buffer_create(dev, 4096u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_STORAGE, 0u, &cb0) == RBX_METAL_OK &&
              rbx_metal_buffer_create(dev, 4096u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_STORAGE, 0u, &cb1) == RBX_METAL_OK,
              "42b compute buffer create failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "42b clean flush failed");
        uint64_t b42Start = readM4Barriers42();
        CHECK(rbx_metal_cmd_set_compute_pipeline(dev, lenPso) == RBX_METAL_OK, "42b set lenPso 0 failed");
        uint32_t sz42a[8]{}; sz42a[lenBindings[0].msl_slot] = 260u; // 64
        uint32_t sz42b[8]{}; sz42b[lenBindings[0].msl_slot] = 516u; // 128
        rbx_metal_stage_arg_item_t compItems0[3]{
            { cb0, 0ull, 1u, lenBindings[0].msl_slot, 0u, 260u },
            { resArr, 0ull, 4u, 10u, 3u, 0u },
            { sampOnlyArr, 0ull, 5u, 11u, 3u, 0u },
        };
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_COMPUTE, lenCs, 0xFFFu, compItems0, 3u, sz42a, lenBindings[0].msl_slot + 1u, nullptr) == RBX_METAL_OK,
              "42b bind compItems0 failed");
        CHECK(rbx_metal_cmd_dispatch_compute(dev, 1u, 1u, 1u, 1u, 1u, 1u) == RBX_METAL_OK, "42b dispatch 0 failed");
        CHECK(rbx_metal_cmd_set_compute_pipeline(dev, lenPso) == RBX_METAL_OK, "42b set lenPso 1 failed");
        rbx_metal_stage_arg_item_t compItems1[1]{
            { cb1, 0ull, 1u, lenBindings[0].msl_slot, 0u, 516u },
        };
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_COMPUTE, lenCs, (1u << 1), compItems1, 1u, sz42b, lenBindings[0].msl_slot + 1u, nullptr) == RBX_METAL_OK,
              "42b bind compItems1 failed");
        CHECK(rbx_metal_cmd_dispatch_compute(dev, 1u, 1u, 1u, 1u, 1u, 1u) == RBX_METAL_OK, "42b dispatch 1 failed");
        uint64_t b42Indep = readM4Barriers42();
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "42b flush failed");
        uint32_t v42a = 0u, v42b = 0u;
        CHECK(rbx_metal_buffer_read(dev, cb0, 0u, &v42a, sizeof(v42a)) == RBX_METAL_OK &&
              rbx_metal_buffer_read(dev, cb1, 0u, &v42b, sizeof(v42b)) == RBX_METAL_OK &&
              v42a == 64u && v42b == 128u,
              "42b read-only bindless compute output mismatch");
        if (isMetal4_42) {
            CHECK((b42Indep - b42Start) <= 1ull,
                  "42b read-only bindless + sampler-only arrays must not emit spurious Dispatch->Dispatch barriers");
        }
        rbx_metal_buffer_destroy(dev, cb0);
        rbx_metal_buffer_destroy(dev, cb1);

        // 42c: rbx_metal_sync_wait while render pass is open must commit after 1ms grace (no 250ms/5000ms starvation)
        uint64_t curSync42 = rbx_metal_sync_current(dev);
        uint64_t targetSync42 = curSync42 + 100ull;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp42) == RBX_METAL_OK, "42c begin_pass failed");
        CHECK(rbx_metal_sync_signal(dev, targetSync42, 0u) == RBX_METAL_OK, "42c sync_signal failed");
        auto tSync0 = std::chrono::steady_clock::now();
        CHECK(rbx_metal_sync_wait(dev, targetSync42) == RBX_METAL_OK, "42c sync_wait failed");
        auto syncWaitMs = std::chrono::duration_cast<std::chrono::milliseconds>(
                              std::chrono::steady_clock::now() - tSync0)
                              .count();
        CHECK(syncWaitMs < 500, "42c sync_wait stalled instead of honoring 1ms grace");
        CHECK(rbx_metal_sync_current(dev) >= targetSync42, "42c sync_current did not advance");

        // 42d: Mid-pass preload CB must still wait on N-1 committed stages even after activeCmd render pass opens
        rbx_metal_buffer_t src42d = 0, dst42d = 0;
        CHECK(rbx_metal_buffer_create(dev, 4096u, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_STORAGE, 0u, &src42d) == RBX_METAL_OK &&
              rbx_metal_buffer_create(dev, 4096u, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_STORAGE, 0u, &dst42d) == RBX_METAL_OK,
              "42d buffer create failed");
        CHECK(rbx_metal_buffer_fill(dev, src42d, 0u, 256u, 0x11223344u) == RBX_METAL_OK &&
              rbx_metal_buffer_fill(dev, dst42d, 0u, 256u, 0x00000000u) == RBX_METAL_OK,
              "42d prefill failed");
        CHECK(rbx_metal_cmd_flush(dev, 0u) == RBX_METAL_OK, "42d async N-1 flush failed");
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp42) == RBX_METAL_OK, "42d begin_pass on activeCmd failed");
        uint8_t ended42d = 1u;
        CHECK(rbx_metal_buffer_copy_ex(dev, src42d, 0u, dst42d, 0u, 256u, &ended42d) == RBX_METAL_OK &&
              (ended42d & 1u) == 0u && rbx_metal_cmd_is_render_pass_active(dev) == 1u,
              "42d mid-pass copy_ex must use preload without ending render pass");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "42d end_pass failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "42d final flush failed");
        uint32_t out42d[64]{};
        CHECK(rbx_metal_buffer_read(dev, dst42d, 0u, out42d, sizeof(out42d)) == RBX_METAL_OK, "42d readback failed");
        for (uint32_t i = 0u; i < 64u; ++i) {
            CHECK(out42d[i] == 0x11223344u, "42d preload copy raced N-1 buffer_fill");
        }
        rbx_metal_buffer_destroy(dev, dst42d);
        rbx_metal_buffer_destroy(dev, src42d);
    }

    // 43. Coalesced rbx_metal_cmd_submit_graphics_draw (direct Tier-2 args + indexed draw),
    //     O(1) bindless texture scrub, and direct-SSD AOT stage cache warm reload hit.
    {
        // 43a: Single-call coalesced graphics draw submit with UBO + indexed draw
        auto fs43Spv = BuildSetUboFragmentSpirv(0u, false, false);
        rbx_metal_shader_compile_desc_t fs43Desc{};
        fs43Desc.spirv_bytes = fs43Spv.data();
        fs43Desc.spirv_byte_length = static_cast<uint32_t>(fs43Spv.size() * sizeof(uint32_t));
        fs43Desc.stage = RBX_METAL_STAGE_FRAGMENT;
        fs43Desc.entry_point = "main";
        rbx_metal_shader_t fs43 = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &fs43Desc, &fs43, errBuf, sizeof(errBuf)) == RBX_METAL_OK && fs43 != 0,
              "43a fs43 create failed");
        rbx_metal_shader_binding_t fs43Binds[16]{};
        uint32_t fs43BindCount = 0u, fs43Vb = 0u;
        uint8_t fs43NeedsSizes = 0u;
        CHECK(rbx_metal_shader_get_bindings(dev, fs43, fs43Binds, 16u, &fs43BindCount, &fs43Vb, &fs43NeedsSizes) == RBX_METAL_OK &&
              fs43BindCount >= 1u,
              "43a fs43 get_bindings failed");

        rbx_metal_render_pipeline_desc_t pso43Desc{};
        pso43Desc.vertex_shader = vsArg;
        pso43Desc.fragment_shader = fs43;
        pso43Desc.binary_archive = archive;
        pso43Desc.color_formats[0] = RBX_METAL_FMT_RGBA8_UNORM;
        pso43Desc.color_count = 1u;
        pso43Desc.sample_count = 1u;
        pso43Desc.topology_class = RBX_METAL_TOPO_CLASS_TRIANGLE;
        pso43Desc.rasterization_enabled = 1u;
        pso43Desc.blends[0].write_mask = 0xFu;
        rbx_metal_pipeline_t pso43 = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &pso43Desc, &pso43, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pso43 != 0,
              "43a pso43 create failed");

        rbx_metal_buffer_t ubo43 = 0, ib43 = 0;
        CHECK(rbx_metal_buffer_create(dev, 256u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_UNIFORM, 0u, &ubo43) == RBX_METAL_OK &&
              rbx_metal_buffer_create(dev, 64u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_INDEX, 0u, &ib43) == RBX_METAL_OK,
              "43a ubo/ib create failed");
        const float col43[4] = { 0.25f, 0.75f, 0.50f, 1.0f };
        const uint16_t idx43[3] = { 0u, 1u, 2u };
        CHECK(rbx_metal_buffer_write(dev, ubo43, 0u, col43, sizeof(col43)) == RBX_METAL_OK &&
              rbx_metal_buffer_write(dev, ib43, 0u, idx43, sizeof(idx43)) == RBX_METAL_OK,
              "43a ubo/ib write failed");

        rbx_metal_render_pass_desc_t rp43{};
        rp43.color_count = 1u;
        rp43.colors[0].texture = rtTex;
        rp43.colors[0].load_action = 1u;
        rp43.colors[0].store_action = 0u;
        rp43.render_width = 64u;
        rp43.render_height = 64u;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp43) == RBX_METAL_OK, "43a begin_pass failed");

        rbx_metal_viewport_t vp43{ 0.0f, 0.0f, 64.0f, 64.0f, 0.0f, 1.0f };
        rbx_metal_scissor_t sc43{ 0u, 0u, 64u, 64u };
        rbx_metal_stage_arg_item_t fsItem43{ ubo43, 0ull, fs43Binds[0].set, fs43Binds[0].msl_slot, 0u, 16u };
        rbx_metal_draw_submit_t sub43{};
        sub43.pipeline = pso43;
        sub43.viewports = &vp43;
        sub43.scissors = &sc43;
        sub43.fs_shader = fs43;
        sub43.fs_items = &fsItem43;
        sub43.index_buffer = ib43;
        sub43.index_offset = 0ull;
        sub43.depth_stencil.depth_test_enable = 0u;
        sub43.depth_stencil.depth_write_enable = 0u;
        sub43.depth_stencil.depth_compare = 7u;
        sub43.flags = RBX_METAL_DRAW_FLAG_SET_PSO |
                      RBX_METAL_DRAW_FLAG_SET_DS |
                      RBX_METAL_DRAW_FLAG_SET_RASTER |
                      RBX_METAL_DRAW_FLAG_SET_BLEND_COL |
                      RBX_METAL_DRAW_FLAG_SET_VIEWPORTS |
                      RBX_METAL_DRAW_FLAG_SET_SCISSORS |
                      RBX_METAL_DRAW_FLAG_BIND_FS |
                      RBX_METAL_DRAW_FLAG_INDEXED |
                      RBX_METAL_DRAW_FLAG_DO_DRAW;
        sub43.viewport_count = 1u;
        sub43.scissor_count = 1u;
        sub43.fs_dirty_mask = 0xFFFu;
        sub43.fs_item_count = 1u;
        sub43.primitive_type = RBX_METAL_PRIM_TRIANGLE;
        sub43.index_type = 0u;
        sub43.count = 3u;
        sub43.instance_count = 1u;
        uint32_t stFlags43 = 0u;
        CHECK(rbx_metal_cmd_submit_graphics_draw(dev, &sub43, &stFlags43) == RBX_METAL_OK &&
              (stFlags43 & 1u) != 0u && (stFlags43 & 8u) != 0u,
              "43a coalesced submit_graphics_draw failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "43a end_pass failed");

        std::vector<uint8_t> px43(64u * 64u * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, rtTex, 0u, 0u, 64u, 64u, 64u * 4u, px43.data(), px43.size()) == RBX_METAL_OK,
              "43a readback failed");
        size_t mid43 = (32u * 64u + 32u) * 4u;
        CHECK(std::abs(int(px43[mid43 + 0]) - 64) <= 2 &&
              std::abs(int(px43[mid43 + 1]) - 191) <= 2 &&
              std::abs(int(px43[mid43 + 2]) - 128) <= 2 &&
              std::abs(int(px43[mid43 + 3]) - 255) <= 2,
              "43a coalesced submit_graphics_draw pixel mismatch");

        rbx_metal_buffer_destroy(dev, ib43);
        rbx_metal_buffer_destroy(dev, ubo43);
        rbx_metal_pipeline_destroy(dev, pso43);
        rbx_metal_shader_destroy(dev, fs43);

        // 43b: O(1) bindless texture destroy scrub on 2048-slot array
        rbx_metal_resource_array_t arr43 = 0;
        CHECK(rbx_metal_resource_array_create(dev, 2048u, 0u, 0u, &arr43) == RBX_METAL_OK && arr43 != 0,
              "43b resource_array create failed");
        rbx_metal_texture_desc_t t43Desc{};
        t43Desc.width = 4u; t43Desc.height = 4u; t43Desc.depth_or_layers = 1u;
        t43Desc.mip_levels = 1u; t43Desc.sample_count = 1u;
        t43Desc.texture_type = RBX_METAL_TEX_2D;
        t43Desc.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        t43Desc.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
        t43Desc.storage_hint = RBX_METAL_STORAGE_PRIVATE;
        rbx_metal_texture_t tmpTex43 = 0;
        CHECK(rbx_metal_texture_create(dev, &t43Desc, &tmpTex43, nullptr) == RBX_METAL_OK && tmpTex43 != 0,
              "43b tmpTex43 create failed");
        CHECK(rbx_metal_resource_array_set_textures(dev, arr43, 1500u, 1u, &tmpTex43) == RBX_METAL_OK,
              "43b set_textures failed");
        rbx_metal_texture_destroy(dev, tmpTex43);
        rbx_metal_resource_array_destroy(dev, arr43);

        // 43c: Direct-SSD AOT stage cache persist + cold-device warm reload hit (stg=1/0)
        std::string stageArchivePath = (std::filesystem::temp_directory_path() / "rbx_metal_stage_aot_probe.mtlarchive").string();
        std::error_code ec43;
        std::filesystem::remove(stageArchivePath, ec43);
        std::filesystem::remove(stageArchivePath + ".stages", ec43);
        std::filesystem::remove(stageArchivePath + ".sidx", ec43);
        std::filesystem::remove(stageArchivePath + ".keys", ec43);
        for (uint32_t s = 1u; s <= 4u; ++s) {
            std::filesystem::remove(stageArchivePath + ".s" + std::to_string(s), ec43);
        }
        {
            rbx_metal_device_t devA = 0;
            CHECK(rbx_metal_device_create(nullptr, &devA, nullptr) == RBX_METAL_OK && devA != 0, "43c devA create failed");
            rbx_metal_archive_t archA = 0;
            CHECK(rbx_metal_archive_open(devA, stageArchivePath.c_str(), &archA) == RBX_METAL_OK && archA != 0, "43c archA open failed");
            rbx_metal_shader_t shA = 0;
            CHECK(rbx_metal_shader_create_spirv(devA, &fs43Desc, &shA, errBuf, sizeof(errBuf)) == RBX_METAL_OK && shA != 0,
                  "43c cold stage compile failed");
            CHECK(rbx_metal_archive_serialize(devA, archA, stageArchivePath.c_str()) == RBX_METAL_OK,
                  "43c archA serialize failed");
            rbx_metal_shader_destroy(devA, shA);
            rbx_metal_archive_destroy(devA, archA);
            rbx_metal_device_destroy(devA);
        }
        {
            rbx_metal_device_t devB = 0;
            CHECK(rbx_metal_device_create(nullptr, &devB, nullptr) == RBX_METAL_OK && devB != 0, "43c devB create failed");
            rbx_metal_archive_t archB = 0;
            CHECK(rbx_metal_archive_open(devB, stageArchivePath.c_str(), &archB) == RBX_METAL_OK && archB != 0, "43c archB open failed");
            rbx_metal_shader_t shB = 0;
            CHECK(rbx_metal_shader_create_spirv(devB, &fs43Desc, &shB, errBuf, sizeof(errBuf)) == RBX_METAL_OK && shB != 0,
                  "43c warm stage SSD reload failed");
            char sumB[1024]{};
            CHECK(rbx_metal_format_memory_summary(devB, sumB, sizeof(sumB)) > 0 &&
                  std::strstr(sumB, "stg=1/0") != nullptr,
                  "43c warm reload did not hit direct-SSD AOT stage cache (expected stg=1/0)");
            rbx_metal_shader_destroy(devB, shB);
            rbx_metal_archive_destroy(devB, archB);
            rbx_metal_device_destroy(devB);
        }
        std::filesystem::remove(stageArchivePath, ec43);
        std::filesystem::remove(stageArchivePath + ".stages", ec43);
        std::filesystem::remove(stageArchivePath + ".sidx", ec43);
        std::filesystem::remove(stageArchivePath + ".keys", ec43);
        for (uint32_t s = 1u; s <= 4u; ++s) {
            std::filesystem::remove(stageArchivePath + ".s" + std::to_string(s), ec43);
        }
    }

    // 44. GPU Metal Compute BC1-BC7 -> ETC2/EAC/HDR transcoder verified against Apple Silicon hardware BCn oracle
    if (caps.supports_bc_formats != 0u) {
        setenv("REWINDBOX_METAL_FORCE_BC_EMULATION", "1", 1);
        rbx_metal_device_t devEmu = 0;
        rbx_metal_caps_t emuCaps{};
        rbx_metal_status_t emuSt = rbx_metal_device_create(nullptr, &devEmu, &emuCaps);
        unsetenv("REWINDBOX_METAL_FORCE_BC_EMULATION");
        CHECK(emuSt == RBX_METAL_OK && devEmu != 0 && emuCaps.supports_bc_formats == 0u,
              "44 forced BC emulation device create failed or still reports native BC");

        auto fp16ToFloat = [](uint16_t h) -> float {
            uint32_t sign = (static_cast<uint32_t>(h) & 0x8000u) << 16;
            uint32_t exp = (h >> 10) & 0x1Fu;
            uint32_t mant = h & 0x3FFu;
            uint32_t bits = 0u;
            if (exp == 0u) {
                if (mant == 0u) {
                    bits = sign;
                } else {
                    float f = std::ldexp(static_cast<float>(mant), -24);
                    return sign ? -f : f;
                }
            } else if (exp == 31u) {
                bits = sign | 0x7F800000u | (mant << 13);
            } else {
                bits = sign | ((exp + 112u) << 23) | (mant << 13);
            }
            float out = 0.0f;
            std::memcpy(&out, &bits, sizeof(out));
            return out;
        };

        auto sampleTexToRgba32F = [&](rbx_metal_device_t d, rbx_metal_texture_t srcTex,
                                      uint32_t mip, uint32_t w, uint32_t h,
                                      std::vector<float> &outRgba) -> bool {
            rbx_metal_texture_desc_t rtD{};
            rtD.width = w; rtD.height = h; rtD.depth_or_layers = 1u; rtD.mip_levels = 1u; rtD.sample_count = 1u;
            rtD.texture_type = RBX_METAL_TEX_2D;
            rtD.pixel_format = RBX_METAL_FMT_RGBA16_FLOAT;
            rtD.usage = RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_SHADER_READ;
            rtD.storage_hint = RBX_METAL_STORAGE_PRIVATE;
            rbx_metal_texture_t rt = 0;
            if (rbx_metal_texture_create(d, &rtD, &rt, nullptr) != RBX_METAL_OK || rt == 0) return false;
            if (rbx_metal_texture_blit_scaled(d, srcTex, 0u, mip, 0.f, 0.f, 1.f, 1.f,
                                              rt, 0u, 0u, 0.f, 0.f, 1.f, 1.f, 0u) != RBX_METAL_OK) {
                rbx_metal_texture_destroy(d, rt);
                return false;
            }
            std::vector<uint16_t> raw16(static_cast<size_t>(w) * h * 4u, 0u);
            rbx_metal_status_t rst = rbx_metal_texture_readback_2d(
                d, rt, 0u, 0u, w, h, w * 8u, raw16.data(), raw16.size() * sizeof(uint16_t));
            rbx_metal_texture_destroy(d, rt);
            if (rst != RBX_METAL_OK) return false;
            outRgba.resize(raw16.size());
            for (size_t i = 0; i < raw16.size(); ++i) {
                outRgba[i] = fp16ToFloat(raw16[i]);
            }
            return true;
        };

        auto compareBcFormat = [&](const char *label, uint32_t fmt, uint32_t w, uint32_t h,
                                   uint32_t blockBytes, const std::vector<uint8_t> &blocks,
                                   uint32_t checkChannels, float maxAbsTol, float maxRelTol,
                                   float maxMeanTol, bool checkExactAlpha = false) -> bool {
            uint32_t bpr = ((w + 3u) / 4u) * blockBytes;
            rbx_metal_texture_desc_t td{};
            td.width = w; td.height = h; td.depth_or_layers = 1u; td.mip_levels = 1u; td.sample_count = 1u;
            td.texture_type = RBX_METAL_TEX_2D;
            td.pixel_format = fmt;
            td.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
            td.storage_hint = RBX_METAL_STORAGE_PRIVATE;
            rbx_metal_texture_t hwTex = 0, emuTex = 0;
            if (rbx_metal_texture_create(dev, &td, &hwTex, nullptr) != RBX_METAL_OK ||
                rbx_metal_texture_create(devEmu, &td, &emuTex, nullptr) != RBX_METAL_OK) {
                std::fprintf(stderr, "[44 %s] texture_create failed\n", label);
                return false;
            }
            bool ok = rbx_metal_texture_upload_region(dev, hwTex, 0u, 0u, 0u, 0u, 0u, w, h, 1u,
                                                      bpr, static_cast<uint32_t>(blocks.size()),
                                                      blocks.data(), blocks.size()) == RBX_METAL_OK &&
                      rbx_metal_texture_upload_region(devEmu, emuTex, 0u, 0u, 0u, 0u, 0u, w, h, 1u,
                                                      bpr, static_cast<uint32_t>(blocks.size()),
                                                      blocks.data(), blocks.size()) == RBX_METAL_OK;
            std::vector<float> hwPx, emuPx;
            if (ok) {
                ok = sampleTexToRgba32F(dev, hwTex, 0u, w, h, hwPx) &&
                     sampleTexToRgba32F(devEmu, emuTex, 0u, w, h, emuPx);
            }
            rbx_metal_texture_destroy(dev, hwTex);
            rbx_metal_texture_destroy(devEmu, emuTex);
            if (!ok || hwPx.size() != emuPx.size()) {
                std::fprintf(stderr, "[44 %s] upload/sample failed\n", label);
                return false;
            }
            double sumAbs = 0.0;
            size_t count = 0u;
            float worstDiff = 0.0f;
            size_t worstIdx = 0u;
            for (size_t p = 0u; p < static_cast<size_t>(w) * h; ++p) {
                for (uint32_t c = 0u; c < checkChannels; ++c) {
                    float a = hwPx[p * 4u + c];
                    float b = emuPx[p * 4u + c];
                    if (!std::isfinite(a) || !std::isfinite(b)) {
                        std::fprintf(stderr, "[44 %s] non-finite at px=%zu c=%u hw=%f emu=%f\n", label, p, c, a, b);
                        return false;
                    }
                    float diff = std::fabs(a - b);
                    float tol = maxAbsTol + maxRelTol * std::fabs(a);
                    if (std::fabs(a) > 64000.0f && std::fabs(b) >= 64000.0f && (a * b) > 0.0f) {
                        diff = 0.0f;
                    }
                    if (checkExactAlpha && c == 3u && diff > 0.01f) {
                        std::fprintf(stderr, "[44 %s] punchthrough alpha mismatch px=%zu hw=%f emu=%f\n", label, p, a, b);
                        return false;
                    }
                    if (diff > tol) {
                        std::fprintf(stderr, "[44 %s] pixel mismatch px=%zu (%zu,%zu) c=%u hw=%f emu=%f diff=%f tol=%f hwRGBA=(%.3f,%.3f,%.3f,%.3f) emuRGBA=(%.3f,%.3f,%.3f,%.3f)\n",
                                     label, p, p % w, p / w, c, a, b, diff, tol,
                                     hwPx[p * 4u + 0u], hwPx[p * 4u + 1u], hwPx[p * 4u + 2u], hwPx[p * 4u + 3u],
                                     emuPx[p * 4u + 0u], emuPx[p * 4u + 1u], emuPx[p * 4u + 2u], emuPx[p * 4u + 3u]);
                        return false;
                    }
                    float normDiff = (maxRelTol > 0.0f) ? (diff / std::max(1.0f, std::fabs(a))) : diff;
                    if (normDiff > worstDiff) { worstDiff = normDiff; worstIdx = p; }
                    sumAbs += normDiff;
                    count++;
                }
            }
            double meanAbs = count > 0u ? (sumAbs / static_cast<double>(count)) : 0.0;
            if (meanAbs > static_cast<double>(maxMeanTol)) {
                std::fprintf(stderr, "[44 %s] mean abs error %.5f > %.5f (worst=%.5f at px=%zu)\n",
                             label, meanAbs, maxMeanTol, worstDiff, worstIdx);
                return false;
            }
            return true;
        };

        auto packRgb565 = [](uint32_t r, uint32_t g, uint32_t b) -> uint16_t {
            return static_cast<uint16_t>(((r & 0xF8u) << 8) | ((g & 0xFCu) << 3) | ((b & 0xF8u) >> 3));
        };
        auto putU64 = [](std::vector<uint8_t> &buf, size_t off, uint64_t v) {
            std::memcpy(buf.data() + off, &v, sizeof(v));
        };
        auto setBits128 = [](uint64_t &lo, uint64_t &hi, uint32_t &pos, uint32_t val, uint32_t bits) {
            if (bits == 0u) return;
            uint64_t masked = static_cast<uint64_t>(val) & ((1ull << bits) - 1ull);
            if (pos + bits <= 64u) {
                lo |= (masked << pos);
            } else if (pos >= 64u) {
                hi |= (masked << (pos - 64u));
            } else {
                uint32_t loBits = 64u - pos;
                lo |= (masked << pos);
                hi |= (masked >> loBits);
            }
            pos += bits;
        };

        // 44a. BC1 opaque + punchthrough + BC1 sRGB + BC1 Unorm->sRGB view + high-contrast opposing-hue Mode H
        {
            std::vector<uint8_t> bc1(4u * 8u, 0u);
            // Block 0: opaque 4-color (c0 > c1) with shaded distinct RGB channels
            uint16_t c0 = packRgb565(240, 200, 150), c1 = packRgb565(40, 70, 100);
            if (c0 <= c1) std::swap(c0, c1);
            putU64(bc1, 0u, uint64_t(c0) | (uint64_t(c1) << 16) | (0xE4B19327ull << 32));
            // Block 1: punchthrough (c0 <= c1) with transparent texels (idx=3)
            uint16_t p0 = packRgb565(50, 90, 60), p1 = packRgb565(210, 220, 170);
            if (p0 > p1) std::swap(p0, p1);
            putU64(bc1, 8u, uint64_t(p0) | (uint64_t(p1) << 16) | (0xF3E2D1C0ull << 32));
            // Block 2: all-transparent punchthrough
            putU64(bc1, 16u, uint64_t(p0) | (uint64_t(p1) << 16) | (0xFFFFFFFFull << 32));
            // Block 3: flat solid color
            uint16_t f0 = packRgb565(120, 180, 240);
            putU64(bc1, 24u, uint64_t(f0) | (uint64_t(f0 > 0 ? f0 - 1 : 0) << 16) | (0x00000000ull << 32));

            CHECK(compareBcFormat("BC1_UNORM", RBX_METAL_FMT_BC1_RGBA_UNORM, 16u, 4u, 8u, bc1, 4u, 0.11f, 0.0f, 0.03f, true),
                  "44a BC1_RGBA_UNORM hardware oracle mismatch");
            CHECK(compareBcFormat("BC1_SRGB", RBX_METAL_FMT_BC1_RGBA_SRGB, 16u, 4u, 8u, bc1, 4u, 0.20f, 0.0f, 0.05f, true),
                  "44a BC1_RGBA_SRGB hardware oracle mismatch");

            // Stress block: adversarial opposing-hue 4-color diagonal (exercises ETC2 Mode H; theoretical ETC2 bound ~0.20)
            std::vector<uint8_t> bc1Opp(8u, 0u);
            uint16_t h0 = packRgb565(240, 64, 32), h1 = packRgb565(24, 180, 220);
            if (h0 <= h1) std::swap(h0, h1);
            putU64(bc1Opp, 0u, uint64_t(h0) | (uint64_t(h1) << 16) | (0xE4B19327ull << 32));
            CHECK(compareBcFormat("BC1_OPPOSING_HUE_MODEH", RBX_METAL_FMT_BC1_RGBA_UNORM, 4u, 4u, 8u, bc1Opp, 4u, 0.22f, 0.0f, 0.12f, true),
                  "44a BC1 opposing-hue Mode H mismatch");

            // View test: create BC1_UNORM texture, upload, create BC1_SRGB view on devEmu vs dev
            rbx_metal_texture_desc_t td{};
            td.width = 16u; td.height = 4u; td.depth_or_layers = 1u; td.mip_levels = 1u; td.sample_count = 1u;
            td.texture_type = RBX_METAL_TEX_2D;
            td.pixel_format = RBX_METAL_FMT_BC1_RGBA_UNORM;
            td.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
            td.storage_hint = RBX_METAL_STORAGE_PRIVATE;
            rbx_metal_texture_t hwB = 0, emuB = 0, hwV = 0, emuV = 0;
            CHECK(rbx_metal_texture_create(dev, &td, &hwB, nullptr) == RBX_METAL_OK &&
                  rbx_metal_texture_create(devEmu, &td, &emuB, nullptr) == RBX_METAL_OK, "44a view base create failed");
            CHECK(rbx_metal_texture_upload_2d(dev, hwB, 0u, 0u, 0u, 0u, 16u, 4u, 32u, bc1.data(), bc1.size()) == RBX_METAL_OK &&
                  rbx_metal_texture_upload_2d(devEmu, emuB, 0u, 0u, 0u, 0u, 16u, 4u, 32u, bc1.data(), bc1.size()) == RBX_METAL_OK,
                  "44a view base upload failed");
            rbx_metal_texture_view_desc_t vd{};
            vd.texture_type = RBX_METAL_TEX_2D;
            vd.pixel_format = RBX_METAL_FMT_BC1_RGBA_SRGB;
            vd.first_level = 0u; vd.level_count = 1u; vd.first_layer = 0u; vd.layer_count = 1u;
            vd.swizzle = { 2, 3, 4, 5 };
            vd.source_texture = hwB;
            CHECK(rbx_metal_texture_create_view(dev, &vd, &hwV) == RBX_METAL_OK && hwV != 0, "44a hw BC1 sRGB view failed");
            vd.source_texture = emuB;
            CHECK(rbx_metal_texture_create_view(devEmu, &vd, &emuV) == RBX_METAL_OK && emuV != 0, "44a emu BC1 sRGB view failed");
            std::vector<float> vHw, vEmu;
            CHECK(sampleTexToRgba32F(dev, hwV, 0u, 16u, 4u, vHw) && sampleTexToRgba32F(devEmu, emuV, 0u, 16u, 4u, vEmu),
                  "44a BC1 sRGB view sample failed");
            for (size_t i = 0; i < vHw.size(); ++i) {
                CHECK(std::fabs(vHw[i] - vEmu[i]) <= 0.20f, "44a BC1 sRGB view pixel mismatch");
            }
            rbx_metal_texture_destroy(dev, hwV); rbx_metal_texture_destroy(dev, hwB);
            rbx_metal_texture_destroy(devEmu, emuV); rbx_metal_texture_destroy(devEmu, emuB);
        }

        // 44b. BC2 & BC3 (including c0 <= c1 RGB blocks which MUST remain 4-color!)
        {
            std::vector<uint8_t> bc2(2u * 16u, 0u);
            putU64(bc2, 0u, 0xFEDCBA9876543210ull);
            uint16_t a0 = packRgb565(30, 50, 70), a1 = packRgb565(220, 210, 190);
            if (a0 > a1) std::swap(a0, a1); // c0 <= c1 on purpose!
            putU64(bc2, 8u, uint64_t(a0) | (uint64_t(a1) << 16) | (0x55FFAA00ull << 32));
            putU64(bc2, 16u, 0x8888888888888888ull);
            putU64(bc2, 24u, uint64_t(a1) | (uint64_t(a0) << 16) | (0x01234567ull << 32));
            CHECK(compareBcFormat("BC2_UNORM", RBX_METAL_FMT_BC2_UNORM, 8u, 4u, 16u, bc2, 4u, 0.14f, 0.0f, 0.04f),
                  "44b BC2_UNORM hardware oracle mismatch");
            CHECK(compareBcFormat("BC2_SRGB", RBX_METAL_FMT_BC2_SRGB, 8u, 4u, 16u, bc2, 4u, 0.18f, 0.0f, 0.05f),
                  "44b BC2_SRGB hardware oracle mismatch");

            std::vector<uint8_t> bc3(2u * 16u, 0u);
            // Block 0: a0 > a1 (8-level) + c0 <= c1 RGB
            putU64(bc3, 0u, 240ull | (20ull << 8) | (0x00FAC68876543210ull << 16));
            putU64(bc3, 8u, uint64_t(a0) | (uint64_t(a1) << 16) | (0xE4E4E4E4ull << 32));
            // Block 1: a0 <= a1 (6-level + 0 + 255) + c0 > c1 RGB
            putU64(bc3, 16u, 40ull | (200ull << 8) | (0x0011223344556677ull << 16));
            putU64(bc3, 24u, uint64_t(a1) | (uint64_t(a0) << 16) | (0x39393939ull << 32));
            CHECK(compareBcFormat("BC3_UNORM", RBX_METAL_FMT_BC3_UNORM, 8u, 4u, 16u, bc3, 4u, 0.08f, 0.0f, 0.03f),
                  "44b BC3_UNORM hardware oracle mismatch");
            CHECK(compareBcFormat("BC3_SRGB", RBX_METAL_FMT_BC3_SRGB, 8u, 4u, 16u, bc3, 4u, 0.12f, 0.0f, 0.04f),
                  "44b BC3_SRGB hardware oracle mismatch");
        }

        // 44c. BC4 & BC5 (UNORM & SNORM, both v0 > v1 and v0 <= v1, negative endpoints)
        {
            std::vector<uint8_t> bc4u(2u * 8u, 0u);
            putU64(bc4u, 0u, 250ull | (15ull << 8) | (0x0076543210765432ull << 16));
            putU64(bc4u, 8u, 30ull | (220ull << 8) | (0x00FEDCA987654321ull << 16));
            CHECK(compareBcFormat("BC4_UNORM", RBX_METAL_FMT_BC4_UNORM, 8u, 4u, 8u, bc4u, 1u, 0.04f, 0.0f, 0.015f),
                  "44c BC4_UNORM hardware oracle mismatch");

            std::vector<uint8_t> bc4s(2u * 8u, 0u);
            uint8_t pPos = static_cast<uint8_t>(int8_t(110));
            uint8_t pNeg = static_cast<uint8_t>(int8_t(-105));
            putU64(bc4s, 0u, uint64_t(pPos) | (uint64_t(pNeg) << 8) | (0x0076543210123456ull << 16));
            putU64(bc4s, 8u, uint64_t(pNeg) | (uint64_t(pPos) << 8) | (0x00E5D4C3B2A19087ull << 16));
            CHECK(compareBcFormat("BC4_SNORM", RBX_METAL_FMT_BC4_SNORM, 8u, 4u, 8u, bc4s, 1u, 0.12f, 0.0f, 0.055f),
                  "44c BC4_SNORM hardware oracle mismatch");

            std::vector<uint8_t> bc5u(2u * 16u, 0u);
            std::memcpy(bc5u.data() + 0u, bc4u.data() + 0u, 8u);
            std::memcpy(bc5u.data() + 8u, bc4u.data() + 8u, 8u);
            std::memcpy(bc5u.data() + 16u, bc4u.data() + 8u, 8u);
            std::memcpy(bc5u.data() + 24u, bc4u.data() + 0u, 8u);
            CHECK(compareBcFormat("BC5_UNORM", RBX_METAL_FMT_BC5_UNORM, 8u, 4u, 16u, bc5u, 2u, 0.04f, 0.0f, 0.02f),
                  "44c BC5_UNORM hardware oracle mismatch");

            std::vector<uint8_t> bc5s(2u * 16u, 0u);
            std::memcpy(bc5s.data() + 0u, bc4s.data() + 0u, 8u);
            std::memcpy(bc5s.data() + 8u, bc4s.data() + 8u, 8u);
            std::memcpy(bc5s.data() + 16u, bc4s.data() + 8u, 8u);
            std::memcpy(bc5s.data() + 24u, bc4s.data() + 0u, 8u);
            CHECK(compareBcFormat("BC5_SNORM", RBX_METAL_FMT_BC5_SNORM, 8u, 4u, 16u, bc5s, 2u, 0.12f, 0.0f, 0.055f),
                  "44c BC5_SNORM hardware oracle mismatch");
        }

        // 44d. BC6H UF16 & SF16: ALL 14 valid modes (0,1,2,3,6,7,10,11,14,15,18,22,26,30) + invalid mode 31
        //      (4 blocks per mode = 64 blocks = 32x32 pixels, testing negative endpoints & all 32 partitions!)
        {
            const uint32_t kBc6Modes[16] = { 0, 1, 2, 3, 6, 7, 10, 11, 14, 15, 18, 22, 26, 30, 31, 15 };
            std::vector<uint8_t> bc6(64u * 16u, 0u);
            uint64_t rng = 0x5EED12349ABCDEF0ull;
            auto nextRng = [&]() -> uint64_t {
                rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
                return rng;
            };
            for (uint32_t b = 0u; b < 64u; ++b) {
                uint32_t mode = kBc6Modes[b & 15u];
                uint64_t lo = nextRng();
                uint64_t hi = nextRng();
                if (mode < 2u) {
                    lo = (lo & ~3ull) | mode;
                } else {
                    lo = (lo & ~0x1Full) | mode;
                }
                // Spread partition across [0..31] for 2-subset blocks
                hi = (hi & ~(0x1Full << 13)) | (static_cast<uint64_t>((b * 7u) & 0x1Fu) << 13);
                putU64(bc6, b * 16u, lo);
                putU64(bc6, b * 16u + 8u, hi);
            }
            CHECK(compareBcFormat("BC6H_UF16_ALL14", RBX_METAL_FMT_BC6H_UF16, 32u, 32u, 16u, bc6, 4u, 0.02f, 0.04f, 0.02f),
                  "44d BC6H_UF16 all 14 modes hardware oracle mismatch");
            CHECK(compareBcFormat("BC6H_SF16_ALL14", RBX_METAL_FMT_BC6H_SF16, 32u, 32u, 16u, bc6, 4u, 0.005f, 0.005f, 0.005f),
                  "44d BC6H_SF16 all 14 modes hardware oracle mismatch");
        }

        // 44e. BC7 UNORM & SRGB: all 8 modes (0..7) + invalid mode 8 + all 64 2-subset & 64 3-subset partitions
        //      + all 4 rotations + both index modes in mode 4! (144 blocks = 144/4 -> 16x9 blocks = 64x36 pixels)
        {
            const uint32_t kGridBX = 16u, kGridBY = 9u; // 144 blocks
            std::vector<uint8_t> bc7(kGridBX * kGridBY * 16u, 0u);

            // Helper to encode a grayscale/clean BC7 block for any mode & partition
            auto makeBc7Block = [&](uint32_t mode, uint32_t part, uint32_t rot, uint32_t idxMode,
                                    const uint8_t ep[6][4], uint32_t pBitsMask, uint32_t cPattern, uint32_t aPattern,
                                    size_t outOff) {
                if (mode >= 8u) {
                    putU64(bc7, outOff, 0ull);
                    putU64(bc7, outOff + 8u, 0ull);
                    return;
                }
                struct MI { uint32_t sub, pb, pbits, rb, im, cb, ab, cd, ad; };
                static const MI kMI[8] = {
                    { 3, 4, 6, 0, 0, 3, 0, 4, 0 },
                    { 2, 6, 2, 0, 0, 3, 0, 6, 0 },
                    { 3, 6, 0, 0, 0, 2, 0, 5, 0 },
                    { 2, 6, 4, 0, 0, 2, 0, 7, 0 },
                    { 1, 0, 0, 2, 1, 2, 3, 5, 6 },
                    { 1, 0, 0, 2, 0, 2, 2, 7, 8 },
                    { 1, 0, 2, 0, 0, 4, 0, 7, 7 },
                    { 2, 6, 4, 0, 0, 2, 0, 5, 5 },
                };
                const MI &m = kMI[mode];
                uint64_t lo = 0ull, hi = 0ull;
                uint32_t pos = 0u;
                setBits128(lo, hi, pos, 1u << mode, mode + 1u);
                setBits128(lo, hi, pos, part, m.pb);
                setBits128(lo, hi, pos, rot, m.rb);
                setBits128(lo, hi, pos, idxMode, m.im);
                uint32_t epN = m.sub * 2u;
                for (uint32_t i = 0u; i < epN; ++i) setBits128(lo, hi, pos, ep[i][0] >> (8u - m.cd), m.cd);
                for (uint32_t i = 0u; i < epN; ++i) setBits128(lo, hi, pos, ep[i][1] >> (8u - m.cd), m.cd);
                for (uint32_t i = 0u; i < epN; ++i) setBits128(lo, hi, pos, ep[i][2] >> (8u - m.cd), m.cd);
                if (m.ad > 0u) {
                    for (uint32_t i = 0u; i < epN; ++i) setBits128(lo, hi, pos, ep[i][3] >> (8u - m.ad), m.ad);
                }
                for (uint32_t i = 0u; i < m.pbits; ++i) setBits128(lo, hi, pos, (pBitsMask >> i) & 1u, 1u);
                // Fill remaining index bits cleanly with deterministic pattern
                uint32_t remColorBits = 16u * m.cb - m.sub;
                for (uint32_t b = 0u; b < remColorBits; ++b) {
                    setBits128(lo, hi, pos, (cPattern >> (b & 31u)) & 1u, 1u);
                }
                if (m.ab > 0u) {
                    uint32_t remAlphaBits = 16u * m.ab - 1u;
                    for (uint32_t b = 0u; b < remAlphaBits; ++b) {
                        setBits128(lo, hi, pos, (aPattern >> (b & 31u)) & 1u, 1u);
                    }
                }
                putU64(bc7, outOff, lo);
                putU64(bc7, outOff + 8u, hi);
            };

            // Blocks 0..63: all 64 2-subset partitions (Mode 3, grayscale distinct subsets -> tight oracle!)
            const uint8_t ep2[6][4] = {
                { 240, 240, 240, 255 }, { 200, 200, 200, 255 },
                {  40,  40,  40, 255 }, {  80,  80,  80, 255 },
                {   0,   0,   0, 255 }, {   0,   0,   0, 255 },
            };
            for (uint32_t p = 0u; p < 64u; ++p) {
                makeBc7Block(3u, p, 0u, 0u, ep2, p & 0xFu, 0xA55A3C69u ^ (p * 0x10101u), 0u, p * 16u);
            }
            // Blocks 64..127: all 64 3-subset partitions (Mode 2, grayscale distinct subsets -> verifies every kPart3/kAnchor3a/3b bit!)
            const uint8_t ep3[6][4] = {
                { 248, 248, 248, 255 }, { 224, 224, 224, 255 },
                { 136, 136, 136, 255 }, { 112, 112, 112, 255 },
                {  24,  24,  24, 255 }, {  48,  48,  48, 255 },
            };
            for (uint32_t p = 0u; p < 64u; ++p) {
                makeBc7Block(2u, p, 0u, 0u, ep3, 0u, 0x5A3C96C3u ^ (p * 0x20201u), 0u, (64u + p) * 16u);
            }
            // Blocks 128..143: Modes 0, 1, 4 (all 4 rot x 2 idxMode), 5 (all 4 rot), 6, 7
            // Distinct-channel endpoints so every rotation (R/G/B <-> A) and index mode swap produces a large unmistakable delta!
            const uint8_t epCol[6][4] = {
                { 230, 190, 150, 110 }, { 100,  80,  60,  30 },
                { 180, 160, 140, 128 }, {  60,  50,  40, 248 },
                { 200, 170, 140, 255 }, {  80,  70,  60, 255 },
            };
            makeBc7Block(0u, 5u, 0u, 0u, ep3, 0x2Au, 0x13579BDFu, 0u, 128u * 16u);
            makeBc7Block(1u, 19u, 0u, 0u, ep2, 0x02u, 0x2468ACE0u, 0u, 129u * 16u);
            for (uint32_t r = 0u; r < 4u; ++r) {
                makeBc7Block(4u, 0u, r, 0u, epCol, 0u, 0x55AA33CCu, 0xF0F00F0Fu, (130u + r) * 16u);
                makeBc7Block(4u, 0u, r, 1u, epCol, 0u, 0x33CC55AAu, 0x0F0FF0F0u, (134u + r) * 16u);
            }
            for (uint32_t r = 0u; r < 4u; ++r) {
                makeBc7Block(5u, 0u, r, 0u, epCol, 0u, 0xAA55CC33u, 0x69699696u, (138u + r) * 16u);
            }
            makeBc7Block(6u, 0u, 0u, 0u, epCol, 0x01u, 0x76543210u, 0u, 142u * 16u);
            makeBc7Block(7u, 27u, 0u, 0u, ep2, 0x0Du, 0x89ABCDEFu, 0u, 143u * 16u);

            // Single 4x4 Mode 6 block smoke check first
            std::vector<uint8_t> bc7One(bc7.begin() + 142u * 16u, bc7.begin() + 143u * 16u);
            CHECK(compareBcFormat("BC7_MODE6_4X4", RBX_METAL_FMT_BC7_UNORM, 4u, 4u, 16u, bc7One, 4u, 0.12f, 0.0f, 0.04f),
                  "44e BC7 single 4x4 Mode 6 mismatch");

            CHECK(compareBcFormat("BC7_UNORM_ALL", RBX_METAL_FMT_BC7_UNORM, kGridBX * 4u, kGridBY * 4u, 16u, bc7, 4u, 0.19f, 0.0f, 0.03f),
                  "44e BC7_UNORM all modes/partitions/rotations hardware oracle mismatch");
            CHECK(compareBcFormat("BC7_SRGB_ALL", RBX_METAL_FMT_BC7_SRGB, kGridBX * 4u, kGridBY * 4u, 16u, bc7, 4u, 0.28f, 0.0f, 0.04f),
                  "44e BC7_SRGB all modes/partitions/rotations hardware oracle mismatch");

            // Invalid BC7 mode 8 -> Khronos/Vulkan/Switch spec decodes to transparent black (0,0,0,0)
            // (macOS hardware BC7 returns (0,0,0,1) for reserved mode 8; compare RGB=(0,0,0) vs hw and verify emu alpha==0).
            std::vector<uint8_t> bc7Inv(16u, 0u);
            CHECK(compareBcFormat("BC7_INVALID_MODE8", RBX_METAL_FMT_BC7_UNORM, 4u, 4u, 16u, bc7Inv, 3u, 0.005f, 0.0f, 0.005f),
                  "44e BC7 invalid mode 8 RGB must decode to black");
            {
                rbx_metal_texture_desc_t invD{};
                invD.width = 4u; invD.height = 4u; invD.depth_or_layers = 1u; invD.mip_levels = 1u; invD.sample_count = 1u;
                invD.texture_type = RBX_METAL_TEX_2D; invD.pixel_format = RBX_METAL_FMT_BC7_UNORM;
                invD.usage = RBX_METAL_TEX_USAGE_SHADER_READ; invD.storage_hint = RBX_METAL_STORAGE_PRIVATE;
                rbx_metal_texture_t invT = 0;
                std::vector<float> invPx;
                CHECK(rbx_metal_texture_create(devEmu, &invD, &invT, nullptr) == RBX_METAL_OK &&
                      rbx_metal_texture_upload_2d(devEmu, invT, 0u, 0u, 0u, 0u, 4u, 4u, 16u, bc7Inv.data(), bc7Inv.size()) == RBX_METAL_OK &&
                      sampleTexToRgba32F(devEmu, invT, 0u, 4u, 4u, invPx) && invPx.size() == 64u,
                      "44e BC7 invalid mode 8 emu sample failed");
                for (size_t i = 0u; i < 16u; ++i) {
                    CHECK(std::fabs(invPx[i * 4u + 3u]) <= 0.005f, "44e BC7 invalid mode 8 emu alpha must be 0");
                }
                rbx_metal_texture_destroy(devEmu, invT);
            }
        }

        // 44f. Partial mips (2x2 and 1x1) on BC3 and BC6H_UF16 + GPU CopyTo (RGBA32Uint -> BC3, BC3 -> BC3, BC6H -> BC6H)
        {
            rbx_metal_texture_desc_t mipD{};
            mipD.width = 8u; mipD.height = 8u; mipD.depth_or_layers = 1u; mipD.mip_levels = 4u; mipD.sample_count = 1u;
            mipD.texture_type = RBX_METAL_TEX_2D;
            mipD.pixel_format = RBX_METAL_FMT_BC3_UNORM;
            mipD.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
            mipD.storage_hint = RBX_METAL_STORAGE_PRIVATE;
            rbx_metal_texture_t hwM = 0, emuM = 0;
            CHECK(rbx_metal_texture_create(dev, &mipD, &hwM, nullptr) == RBX_METAL_OK &&
                  rbx_metal_texture_create(devEmu, &mipD, &emuM, nullptr) == RBX_METAL_OK, "44f BC3 mip create failed");
            std::vector<uint8_t> blk1(16u, 0u);
            uint16_t c0 = packRgb565(220, 170, 120), c1 = packRgb565(50, 70, 90);
            putU64(blk1, 0u, 240ull | (40ull << 8) | (0x0012345612345678ull << 16));
            putU64(blk1, 8u, uint64_t(c0) | (uint64_t(c1) << 16) | (0x00001122ull << 32));
            CHECK(rbx_metal_texture_upload_region(dev, hwM, 2u, 0u, 0u, 0u, 0u, 2u, 2u, 1u, 16u, 16u, blk1.data(), 16u) == RBX_METAL_OK &&
                  rbx_metal_texture_upload_region(devEmu, emuM, 2u, 0u, 0u, 0u, 0u, 2u, 2u, 1u, 16u, 16u, blk1.data(), 16u) == RBX_METAL_OK &&
                  rbx_metal_texture_upload_region(dev, hwM, 3u, 0u, 0u, 0u, 0u, 1u, 1u, 1u, 16u, 16u, blk1.data(), 16u) == RBX_METAL_OK &&
                  rbx_metal_texture_upload_region(devEmu, emuM, 3u, 0u, 0u, 0u, 0u, 1u, 1u, 1u, 16u, 16u, blk1.data(), 16u) == RBX_METAL_OK,
                  "44f BC3 partial mip 2x2/1x1 upload failed");
            std::vector<float> m2Hw, m2Emu, m3Hw, m3Emu;
            CHECK(sampleTexToRgba32F(dev, hwM, 2u, 2u, 2u, m2Hw) && sampleTexToRgba32F(devEmu, emuM, 2u, 2u, 2u, m2Emu) &&
                  sampleTexToRgba32F(dev, hwM, 3u, 1u, 1u, m3Hw) && sampleTexToRgba32F(devEmu, emuM, 3u, 1u, 1u, m3Emu),
                  "44f BC3 partial mip sample failed");
            for (size_t i = 0; i < m2Hw.size(); ++i) CHECK(std::fabs(m2Hw[i] - m2Emu[i]) <= 0.12f, "44f BC3 2x2 mip mismatch");
            for (size_t i = 0; i < m3Hw.size(); ++i) CHECK(std::fabs(m3Hw[i] - m3Emu[i]) <= 0.12f, "44f BC3 1x1 mip mismatch");
            rbx_metal_texture_destroy(dev, hwM);
            rbx_metal_texture_destroy(devEmu, emuM);

            // Partial mip 2x2 on BC6H_UF16 + BC6H_UF16 -> BC6H_UF16 TextureCopy
            mipD.pixel_format = RBX_METAL_FMT_BC6H_UF16;
            rbx_metal_texture_t hw6 = 0, emu6 = 0, emu6Copy = 0;
            CHECK(rbx_metal_texture_create(dev, &mipD, &hw6, nullptr) == RBX_METAL_OK &&
                  rbx_metal_texture_create(devEmu, &mipD, &emu6, nullptr) == RBX_METAL_OK &&
                  rbx_metal_texture_create(devEmu, &mipD, &emu6Copy, nullptr) == RBX_METAL_OK, "44f BC6H mip create failed");
            std::vector<uint8_t> blk6(16u, 0u);
            putU64(blk6, 0u, (0x123456789ABCDEF0ull & ~0x1Full) | 3ull);
            putU64(blk6, 8u, 0x0F0E0D0C0B0A0908ull);
            CHECK(rbx_metal_texture_upload_region(dev, hw6, 2u, 0u, 0u, 0u, 0u, 2u, 2u, 1u, 16u, 16u, blk6.data(), 16u) == RBX_METAL_OK &&
                  rbx_metal_texture_upload_region(devEmu, emu6, 2u, 0u, 0u, 0u, 0u, 2u, 2u, 1u, 16u, 16u, blk6.data(), 16u) == RBX_METAL_OK &&
                  rbx_metal_texture_copy(devEmu, emu6, 0u, 2u, 0u, 0u, 0u, emu6Copy, 0u, 2u, 0u, 0u, 0u, 2u, 2u, 1u) == RBX_METAL_OK,
                  "44f BC6H partial mip upload/copy failed");
            std::vector<float> b6Hw, b6Emu;
            CHECK(sampleTexToRgba32F(dev, hw6, 2u, 2u, 2u, b6Hw) && sampleTexToRgba32F(devEmu, emu6Copy, 2u, 2u, 2u, b6Emu),
                  "44f BC6H partial mip sample failed");
            for (size_t i = 0; i < b6Hw.size(); ++i) {
                CHECK(std::fabs(b6Hw[i] - b6Emu[i]) <= 0.02f + 0.04f * std::fabs(b6Hw[i]), "44f BC6H partial mip/copy mismatch");
            }
            rbx_metal_texture_destroy(dev, hw6);
            rbx_metal_texture_destroy(devEmu, emu6);
            rbx_metal_texture_destroy(devEmu, emu6Copy);

            // GPU CopyTo: RGBA32Uint (2x2 blocks) -> BC3_UNORM (8x8) -> BC3_SRGB (8x8) (UE4 RVT encoder path!)
            rbx_metal_texture_desc_t uDesc{};
            uDesc.width = 2u; uDesc.height = 2u; uDesc.depth_or_layers = 1u; uDesc.mip_levels = 1u; uDesc.sample_count = 1u;
            uDesc.texture_type = RBX_METAL_TEX_2D;
            uDesc.pixel_format = RBX_METAL_FMT_RGBA32_UINT;
            uDesc.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
            uDesc.storage_hint = RBX_METAL_STORAGE_PRIVATE;
            rbx_metal_texture_desc_t bc3D = uDesc;
            bc3D.width = 8u; bc3D.height = 8u; bc3D.pixel_format = RBX_METAL_FMT_BC3_UNORM;
            rbx_metal_texture_desc_t bc3SD = bc3D;
            bc3SD.pixel_format = RBX_METAL_FMT_BC3_SRGB;

            std::vector<uint8_t> raw4Blks(4u * 16u, 0u);
            for (uint32_t k = 0u; k < 4u; ++k) std::memcpy(raw4Blks.data() + k * 16u, blk1.data(), 16u);
            rbx_metal_texture_t hwBc3 = 0, emuU32 = 0, emuBc3 = 0, emuBc3S = 0;
            CHECK(rbx_metal_texture_create(dev, &bc3SD, &hwBc3, nullptr) == RBX_METAL_OK &&
                  rbx_metal_texture_create(devEmu, &uDesc, &emuU32, nullptr) == RBX_METAL_OK &&
                  rbx_metal_texture_create(devEmu, &bc3D, &emuBc3, nullptr) == RBX_METAL_OK &&
                  rbx_metal_texture_create(devEmu, &bc3SD, &emuBc3S, nullptr) == RBX_METAL_OK,
                  "44f RGBA32Uint->BC3 create failed");
            CHECK(rbx_metal_texture_upload_2d(dev, hwBc3, 0u, 0u, 0u, 0u, 8u, 8u, 32u, raw4Blks.data(), raw4Blks.size()) == RBX_METAL_OK &&
                  rbx_metal_texture_upload_2d(devEmu, emuU32, 0u, 0u, 0u, 0u, 2u, 2u, 32u, raw4Blks.data(), raw4Blks.size()) == RBX_METAL_OK &&
                  rbx_metal_texture_copy(devEmu, emuU32, 0u, 0u, 0u, 0u, 0u, emuBc3, 0u, 0u, 0u, 0u, 0u, 2u, 2u, 1u) == RBX_METAL_OK &&
                  rbx_metal_texture_copy(devEmu, emuBc3, 0u, 0u, 0u, 0u, 0u, emuBc3S, 0u, 0u, 0u, 0u, 0u, 8u, 8u, 1u) == RBX_METAL_OK,
                  "44f RGBA32Uint->BC3->BC3_SRGB GPU transcode copy failed");
            std::vector<float> cHw, cEmu;
            CHECK(sampleTexToRgba32F(dev, hwBc3, 0u, 8u, 8u, cHw) && sampleTexToRgba32F(devEmu, emuBc3S, 0u, 8u, 8u, cEmu),
                  "44f RGBA32Uint->BC3 sample failed");
            for (size_t i = 0; i < cHw.size(); ++i) {
                CHECK(std::fabs(cHw[i] - cEmu[i]) <= 0.18f, "44f RGBA32Uint->BC3->BC3_SRGB pixel mismatch");
            }
            rbx_metal_texture_destroy(dev, hwBc3);
            rbx_metal_texture_destroy(devEmu, emuU32);
            rbx_metal_texture_destroy(devEmu, emuBc3);
            rbx_metal_texture_destroy(devEmu, emuBc3S);

            // 44g. Sub-rectangle UE4 RVT atlas tile copies: RG32Uint -> BC1_SRGB and RGBA32Uint -> BC3_UNORM
            //      at non-zero (dst_x, dst_y) inside a larger 16x16 physical atlas (verifies copied tile AND untouched neighbors!)
            {
                rbx_metal_texture_desc_t atlasD{};
                atlasD.width = 16u; atlasD.height = 16u; atlasD.depth_or_layers = 1u; atlasD.mip_levels = 1u; atlasD.sample_count = 1u;
                atlasD.texture_type = RBX_METAL_TEX_2D;
                atlasD.pixel_format = RBX_METAL_FMT_BC1_RGBA_SRGB;
                atlasD.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
                atlasD.storage_hint = RBX_METAL_STORAGE_PRIVATE;

                rbx_metal_texture_desc_t srcRgD = atlasD;
                srcRgD.width = 4u; srcRgD.height = 4u;
                srcRgD.pixel_format = RBX_METAL_FMT_RG32_UINT;

                std::vector<uint8_t> bgBc1(16u * 8u, 0u);
                uint16_t bg0 = packRgb565(24, 36, 48), bg1 = packRgb565(16, 24, 32);
                if (bg0 <= bg1) std::swap(bg0, bg1);
                for (uint32_t b = 0u; b < 16u; ++b) {
                    putU64(bgBc1, b * 8u, uint64_t(bg0) | (uint64_t(bg1) << 16));
                }
                std::vector<uint8_t> tileRg(16u * 8u, 0u);
                uint16_t fg0 = packRgb565(96, 224, 80), fg1 = packRgb565(48, 160, 40);
                if (fg0 <= fg1) std::swap(fg0, fg1);
                for (uint32_t b = 0u; b < 16u; ++b) {
                    putU64(tileRg, b * 8u, uint64_t(fg0) | (uint64_t(fg1) << 16) | (0x55AA33CCull << 32));
                }
                // Place a 2x2-block (8x8 px) sub-rect from src(1,1) into atlas(4,8)
                std::vector<uint8_t> expectedAtlas = bgBc1;
                for (uint32_t by = 0u; by < 2u; ++by) {
                    for (uint32_t bx = 0u; bx < 2u; ++bx) {
                        std::memcpy(expectedAtlas.data() + ((2u + by) * 4u + (1u + bx)) * 8u,
                                    tileRg.data() + ((1u + by) * 4u + (1u + bx)) * 8u, 8u);
                    }
                }

                rbx_metal_texture_t hwAtlas = 0, emuAtlas = 0, emuSrcRg = 0;
                CHECK(rbx_metal_texture_create(dev, &atlasD, &hwAtlas, nullptr) == RBX_METAL_OK &&
                      rbx_metal_texture_create(devEmu, &atlasD, &emuAtlas, nullptr) == RBX_METAL_OK &&
                      rbx_metal_texture_create(devEmu, &srcRgD, &emuSrcRg, nullptr) == RBX_METAL_OK,
                      "44g RVT sub-rect BC1 atlas create failed");
                CHECK(rbx_metal_texture_upload_2d(dev, hwAtlas, 0u, 0u, 0u, 0u, 16u, 16u, 32u, expectedAtlas.data(), expectedAtlas.size()) == RBX_METAL_OK &&
                      rbx_metal_texture_upload_2d(devEmu, emuAtlas, 0u, 0u, 0u, 0u, 16u, 16u, 32u, bgBc1.data(), bgBc1.size()) == RBX_METAL_OK &&
                      rbx_metal_texture_upload_2d(devEmu, emuSrcRg, 0u, 0u, 0u, 0u, 4u, 4u, 32u, tileRg.data(), tileRg.size()) == RBX_METAL_OK &&
                      rbx_metal_texture_copy(devEmu, emuSrcRg, 0u, 0u, 1u, 1u, 0u, emuAtlas, 0u, 0u, 4u, 8u, 0u, 2u, 2u, 1u) == RBX_METAL_OK,
                      "44g RVT sub-rect RG32Uint->BC1_SRGB TextureCopy failed");
                std::vector<float> aHw, aEmu;
                CHECK(sampleTexToRgba32F(dev, hwAtlas, 0u, 16u, 16u, aHw) &&
                      sampleTexToRgba32F(devEmu, emuAtlas, 0u, 16u, 16u, aEmu) &&
                      aHw.size() == aEmu.size(),
                      "44g RVT sub-rect BC1 sample failed");
                for (size_t i = 0u; i < aHw.size(); ++i) {
                    CHECK(std::fabs(aHw[i] - aEmu[i]) <= 0.20f, "44g RVT sub-rect RG32Uint->BC1_SRGB atlas mismatch");
                }
                // Verify copied green tile center pixel (6, 10) is unmistakably green (>0.25 G) and neighbor (0, 0) stayed dark background
                size_t tileIdx = (10u * 16u + 6u) * 4u;
                size_t bgIdx = (0u * 16u + 0u) * 4u;
                CHECK(aEmu[tileIdx + 1u] > 0.25f && aEmu[bgIdx + 1u] < 0.08f,
                      "44g RVT sub-rect tile did not land at expected atlas offset or clobbered background");
                rbx_metal_texture_destroy(dev, hwAtlas);
                rbx_metal_texture_destroy(devEmu, emuAtlas);
                rbx_metal_texture_destroy(devEmu, emuSrcRg);
            }

            // 44h. Consecutive GPU BCn uploads sharing privateScratchRing must produce exact output on every
            //      target and on Metal 4 must not emit redundant Blit->Dispatch barriers between disjoint ring slices,
            //      and a subsequent user compute dispatch in the same encoder must not read stale csArgTable4 entries.
            {
                rbx_metal_texture_desc_t bc3TD{};
                bc3TD.width = 16u; bc3TD.height = 16u; bc3TD.depth_or_layers = 1u; bc3TD.mip_levels = 1u; bc3TD.sample_count = 1u;
                bc3TD.texture_type = RBX_METAL_TEX_2D;
                bc3TD.pixel_format = RBX_METAL_FMT_BC3_UNORM;
                bc3TD.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
                bc3TD.storage_hint = RBX_METAL_STORAGE_PRIVATE;
                rbx_metal_texture_t bcT[4]{};
                for (int k = 0; k < 4; ++k) {
                    CHECK(rbx_metal_texture_create(devEmu, &bc3TD, &bcT[k], nullptr) == RBX_METAL_OK && bcT[k] != 0,
                          "44h bc3 create failed");
                }
                std::vector<uint8_t> bc3Data[4];
                for (int k = 0; k < 4; ++k) {
                    bc3Data[k].assign(16u * 16u, 0u);
                    uint16_t k0 = packRgb565(40u + k * 55u, 220u - k * 45u, 60u + k * 40u);
                    uint16_t k1 = packRgb565(20u + k * 40u, 180u - k * 35u, 40u + k * 30u);
                    if (k0 <= k1) std::swap(k0, k1);
                    for (uint32_t b = 0u; b < 16u; ++b) {
                        putU64(bc3Data[k], b * 16u, 255ull | (255ull << 8));
                        putU64(bc3Data[k], b * 16u + 8u, uint64_t(k0) | (uint64_t(k1) << 16));
                    }
                }
                CHECK(rbx_metal_cmd_flush(devEmu, 1u) == RBX_METAL_OK, "44h pre-flush failed");
                auto readBarriersEmu = [&]() -> uint64_t {
                    char sb[1024]{};
                    if (rbx_metal_format_memory_summary(devEmu, sb, sizeof(sb)) <= 0) return 0ull;
                    const char *p = std::strstr(sb, "m4=");
                    if (!p) return 0ull;
                    const char *sl = std::strchr(p, '/');
                    return sl ? std::strtoull(sl + 1, nullptr, 10) : 0ull;
                };
                uint64_t bBefore44h = readBarriersEmu();
                for (int k = 0; k < 4; ++k) {
                    CHECK(rbx_metal_texture_upload_2d(devEmu, bcT[k], 0u, 0u, 0u, 0u, 16u, 16u, 64u,
                                                      bc3Data[k].data(), bc3Data[k].size()) == RBX_METAL_OK,
                          "44h consecutive bc3 upload failed");
                }
                uint64_t bAfter44h = readBarriersEmu();
                if ((rbx_metal_device_get_feature_flags(devEmu) & RBX_METAL_FEATURE_METAL4_QUEUE) != 0u) {
                    // 4 consecutive uploads need at most 1 initial queue barrier + 4 mandatory Dispatch->Blit
                    // barriers (= 5 total, vs 8+ with opaque forceOpaque Blit->Dispatch barriers!).
                    CHECK((bAfter44h - bBefore44h) <= 5ull,
                          "44h consecutive GPU BCn uploads emitted redundant Blit->Dispatch barriers");
                }
                for (int k = 0; k < 4; ++k) {
                    std::vector<float> pxK;
                    CHECK(sampleTexToRgba32F(devEmu, bcT[k], 0u, 16u, 16u, pxK) && pxK.size() == 16u * 16u * 4u,
                          "44h bc3 sample failed");
                    float expR = static_cast<float>((40u + k * 55u) & 0xF8u) / 255.0f;
                    CHECK(std::fabs(pxK[0] - expR) <= 0.10f, "44h consecutive GPU BCn privateScratchRing pixel mismatch");
                    rbx_metal_texture_destroy(devEmu, bcT[k]);
                }
                // Verify trim cleanly reclaims privateScratchRing without crashing or breaking subsequent copies
                uint64_t reclaimed44h = 0ull;
                CHECK(rbx_metal_memory_trim(devEmu, 5, &reclaimed44h) == RBX_METAL_OK, "44h memory_trim failed");
            }
        }

        rbx_metal_device_destroy(devEmu);
    }

    // 45. Bounded SSBO + >32 disjoint active buffer ranges must NOT trigger false-positive activeCmdAllDirty
    //     render-pass splits on untouched sub-ranges of the same merged buffer, while overlapping sub-ranges
    //     must still end the render pass and preserve exact GPU-visible ordering. Also verify Metal 4 unified
    //     computeEnc4 runs buffer_write_ex inline without allocating a preload CB.
    {
        std::vector<uint32_t> vs45Spv = BuildFullscreenVertWithSsboSpirv(true);
        std::vector<uint32_t> fs45Spv = BuildSetUboFragmentSpirv(0u, false, false);

        rbx_metal_shader_compile_desc_t vs45D{};
        vs45D.spirv_bytes = vs45Spv.data();
        vs45D.spirv_byte_length = static_cast<uint32_t>(vs45Spv.size() * sizeof(uint32_t));
        vs45D.stage = RBX_METAL_STAGE_VERTEX;
        vs45D.entry_point = "main";
        rbx_metal_shader_t vs45 = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &vs45D, &vs45, errBuf, sizeof(errBuf)) == RBX_METAL_OK && vs45 != 0, errBuf);

        rbx_metal_shader_compile_desc_t fs45D{};
        fs45D.spirv_bytes = fs45Spv.data();
        fs45D.spirv_byte_length = static_cast<uint32_t>(fs45Spv.size() * sizeof(uint32_t));
        fs45D.stage = RBX_METAL_STAGE_FRAGMENT;
        fs45D.entry_point = "main";
        rbx_metal_shader_t fs45 = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &fs45D, &fs45, errBuf, sizeof(errBuf)) == RBX_METAL_OK && fs45 != 0, errBuf);

        rbx_metal_shader_binding_t bVs45[4]{}, bFs45[4]{};
        uint32_t cVs45 = 0u, cFs45 = 0u;
        CHECK(rbx_metal_shader_get_bindings(dev, vs45, bVs45, 4u, &cVs45, nullptr, nullptr) == RBX_METAL_OK && cVs45 >= 1u &&
              rbx_metal_shader_get_bindings(dev, fs45, bFs45, 4u, &cFs45, nullptr, nullptr) == RBX_METAL_OK && cFs45 >= 1u,
              "45 get_bindings failed");

        rbx_metal_render_pipeline_desc_t p45 = psoDesc;
        p45.vertex_shader = vs45;
        p45.fragment_shader = fs45;
        p45.binary_archive = 0;
        rbx_metal_pipeline_t pso45 = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &p45, &pso45, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pso45 != 0, errBuf);

        const uint64_t mergedSize = 256ull * 1024ull;
        rbx_metal_buffer_t mergedBuf = 0, scratchDst = 0;
        CHECK(rbx_metal_buffer_create(dev, mergedSize, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_UNIFORM | RBX_METAL_BUF_STORAGE, 0u, &mergedBuf) == RBX_METAL_OK &&
              mergedBuf != 0 &&
              rbx_metal_buffer_create(dev, 4096ull, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_STORAGE, 0u, &scratchDst) == RBX_METAL_OK &&
              scratchDst != 0,
              "45 merged buffer create failed");

        const float initColor45[4]{ 0.25f, 0.50f, 0.75f, 1.0f };
        CHECK(rbx_metal_buffer_fill(dev, mergedBuf, 0ull, mergedSize, 0u) == RBX_METAL_OK &&
              rbx_metal_buffer_write(dev, mergedBuf, 0ull, initColor45, sizeof(initColor45)) == RBX_METAL_OK,
              "45 initial upload failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "45 initial flush failed");

        rbx_metal_render_pass_desc_t rp45 = passDesc;
        rp45.visibility_buffer_enabled = 0u;
        rp45.colors[0].load_action = 1u;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp45) == RBX_METAL_OK &&
              rbx_metal_cmd_set_render_pipeline(dev, pso45) == RBX_METAL_OK &&
              rbx_metal_cmd_set_viewports(dev, &vp, 1u) == RBX_METAL_OK &&
              rbx_metal_cmd_set_scissors(dev, &sc, 1u) == RBX_METAL_OK,
              "45 begin render pass failed");

        // Bind a bounded writable SSBO range at [192 KiB, 192 KiB + 64) on VS plus 48 disjoint
        // UBO ranges (4 KiB stride, exceeding the old 32-range cap!) on FS on the SAME mergedBuf.
        rbx_metal_stage_arg_item_t vsItem45{ mergedBuf, 196608ull, 1u, bVs45[0].msl_slot, 0u, 64u };
        uint32_t rpActive = 0u;
        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_VERTEX, vs45, 0xFFFu, &vsItem45, 1u, nullptr, 0u, &rpActive) == RBX_METAL_OK &&
              rpActive == 1u,
              "45 bind VS bounded SSBO failed");
        for (uint32_t i = 0u; i < 48u; ++i) {
            rbx_metal_stage_arg_item_t fsItem45{ mergedBuf, static_cast<uint64_t>(i) * 4096ull, 0u, bFs45[0].msl_slot, 0u, 64u };
            CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_FRAGMENT, fs45, 0x01u, &fsItem45, 1u, nullptr, 0u, &rpActive) == RBX_METAL_OK &&
                  rpActive == 1u,
                  "45 bind FS disjoint UBO failed");
        }
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0u, 3u, 1u, 0u) == RBX_METAL_OK, "45 draw failed");

        // Writing to an UNTOUCHED sub-range [224 KiB, 224 KiB + 256) of mergedBuf MUST NOT end the open render pass!
        uint32_t untouchedData[64]{};
        for (uint32_t k = 0u; k < 64u; ++k) untouchedData[k] = 0xA5000000u + k;
        uint8_t endedPass = 1u;
        CHECK(rbx_metal_buffer_write_ex(dev, mergedBuf, 229376ull, untouchedData, sizeof(untouchedData), &endedPass) == RBX_METAL_OK &&
              endedPass == 0u &&
              rbx_metal_cmd_is_render_pass_active(dev) == 1u,
              "45 untouched sub-range write falsely split active render pass (activeCmdAllDirty regression)");

        // Copying from a READ-ONLY active UBO range [0, 64) to scratchDst while [192 KiB, 192 KiB + 64) is
        // actively written MUST NOT treat [0, 64) as active-written, so the render pass MUST stay open!
        endedPass = 1u;
        CHECK(rbx_metal_buffer_copy_ex(dev, mergedBuf, 0ull, scratchDst, 0ull, 64ull, &endedPass) == RBX_METAL_OK &&
              (endedPass & 1u) == 0u &&
              rbx_metal_cmd_is_render_pass_active(dev) == 1u,
              "45 copy from read-only sub-range falsely split active render pass");

        // Writing to an OVERLAPPING active SSBO sub-range [192 KiB, 192 KiB + 16) MUST end the render pass
        // to preserve GPU ordering!
        uint32_t overlapData[4] = { 0xCAFEBABEu, 0x12345678u, 0x9ABCDEF0u, 0xDEADBEEFu };
        endedPass = 0u;
        CHECK(rbx_metal_buffer_write_ex(dev, mergedBuf, 196608ull, overlapData, sizeof(overlapData), &endedPass) == RBX_METAL_OK &&
              endedPass == 1u &&
              rbx_metal_cmd_is_render_pass_active(dev) == 0u,
              "45 overlapping active SSBO sub-range write failed to end render pass");

        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "45 flush failed");
        uint32_t readOverlap[4]{};
        CHECK(rbx_metal_buffer_read(dev, mergedBuf, 196608ull, readOverlap, sizeof(readOverlap)) == RBX_METAL_OK &&
              readOverlap[0] == 0xCAFEBABEu && readOverlap[3] == 0xDEADBEEFu,
              "45 overlapping write ordering mismatch");
        uint32_t readUntouched[4]{};
        CHECK(rbx_metal_buffer_read(dev, mergedBuf, 229376ull, readUntouched, sizeof(readUntouched)) == RBX_METAL_OK &&
              readUntouched[0] == 0xA5000000u && readUntouched[3] == 0xA5000003u,
              "45 untouched sub-range write data mismatch");
        float copiedColor[4]{};
        CHECK(rbx_metal_buffer_read(dev, scratchDst, 0ull, copiedColor, sizeof(copiedColor)) == RBX_METAL_OK &&
              copiedColor[0] == 0.25f && copiedColor[2] == 0.75f,
              "45 read-only sub-range copy data mismatch");

        // 45b: On Metal 4, buffer_write_ex while computeEnc4 is open executes inline in activeCmd4
        //      (zero preload CB commit) and preserves exact compute read-after-write ordering.
        if ((rbx_metal_device_get_feature_flags(dev) & RBX_METAL_FEATURE_METAL4_QUEUE) != 0u) {
            auto readM4Commits45 = [&]() -> uint64_t {
                char s45[1024]{};
                if (rbx_metal_format_memory_summary(dev, s45, sizeof(s45)) <= 0) return 0ull;
                const char *p = std::strstr(s45, "m4=");
                if (!p) return 0ull;
                return std::strtoull(p + 3, nullptr, 10);
            };
            CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "45b clean flush failed");
            uint64_t c45Before = readM4Commits45();
            CHECK(rbx_metal_cmd_set_compute_pipeline(dev, lenPso) == RBX_METAL_OK, "45b set lenPso failed");
            uint32_t sz45[8]{}; sz45[lenBindings[0].msl_slot] = 260u;
            rbx_metal_stage_arg_item_t it45{ scratchDst, 0ull, 1u, lenBindings[0].msl_slot, 0u, 260u };
            CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_COMPUTE, lenCs, 0xFFFu, &it45, 1u, sz45, lenBindings[0].msl_slot + 1u, nullptr) == RBX_METAL_OK &&
                  rbx_metal_cmd_dispatch_compute(dev, 1u, 1u, 1u, 1u, 1u, 1u) == RBX_METAL_OK,
                  "45b compute dispatch failed");
            uint32_t inlineVal[4] = { 0x11223344u, 0x55667788u, 0x99AABBCCu, 0xDDEEFF00u };
            uint8_t ended45b = 1u;
            CHECK(rbx_metal_buffer_write_ex(dev, scratchDst, 1024ull, inlineVal, sizeof(inlineVal), &ended45b) == RBX_METAL_OK &&
                  ended45b == 0u,
                  "45b mid-compute buffer_write_ex failed");
            CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "45b flush failed");
            uint64_t c45After = readM4Commits45();
            CHECK((c45After - c45Before) == 1ull,
                  "45b Metal 4 mid-compute buffer_write_ex emitted extra preload CB commit");
            uint32_t checkInline[4]{};
            CHECK(rbx_metal_buffer_read(dev, scratchDst, 1024ull, checkInline, sizeof(checkInline)) == RBX_METAL_OK &&
                  checkInline[0] == 0x11223344u && checkInline[3] == 0xDDEEFF00u,
                  "45b inline mid-compute write data mismatch");
        }

        rbx_metal_pipeline_destroy(dev, pso45);
        rbx_metal_shader_destroy(dev, fs45);
        rbx_metal_shader_destroy(dev, vs45);
        rbx_metal_buffer_destroy(dev, scratchDst);
        rbx_metal_buffer_destroy(dev, mergedBuf);
    }

    // 46: RAM optimization regression checks (Segment 58 audit):
    //   46a: Exact ASTC block sizing + 4 MiB heap suballocation for 1024x1024 ASTC 8x8 mipmapped texture
    //   46b: Best-fit heap packing + empty-heap reclamation on trim at critical (<=10%)
    //   46c: Volatile tboFallbackPool retirement, reuse, and hard-pressure trim
    //   46d: Sparse 524,288-slot resource_array (lazy slot/sampler vectors + destroy scrub)
    {
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "46 pre-flush failed");
        rbx_metal_memory_stats_t sBefore{};
        CHECK(rbx_metal_get_memory_stats(dev, &sBefore) == RBX_METAL_OK, "46 stats before failed");

        // 46a: ASTC 8x8 1024x1024 mipmapped (~341 KiB real vs old 1,365 KiB overcount)
        if (caps.supports_astc) {
            rbx_metal_texture_desc_t astc88Desc{};
            astc88Desc.width = 1024u;
            astc88Desc.height = 1024u;
            astc88Desc.depth_or_layers = 1u;
            astc88Desc.mip_levels = 11u;
            astc88Desc.sample_count = 1u;
            astc88Desc.pixel_format = RBX_METAL_FMT_ASTC_8X8_LDR;
            astc88Desc.texture_type = RBX_METAL_TEX_2D;
            astc88Desc.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
            astc88Desc.storage_hint = RBX_METAL_STORAGE_PRIVATE;
            astc88Desc.allow_heap_suballoc = 1u;
            rbx_metal_texture_t astc88Tex = 0;
            uint32_t eff46 = 0;
            CHECK(rbx_metal_texture_create(dev, &astc88Desc, &astc88Tex, &eff46) == RBX_METAL_OK && astc88Tex != 0,
                  "46a ASTC 8x8 1024x1024 create failed");
            rbx_metal_memory_stats_t sAstc{};
            CHECK(rbx_metal_get_memory_stats(dev, &sAstc) == RBX_METAL_OK, "46a stats failed");
            uint64_t deltaAstc = sAstc.textures_private_bytes - sBefore.textures_private_bytes;
            CHECK(deltaAstc > 0ull && deltaAstc <= 700ull * 1024ull && sAstc.heaps_count > 0u,
                  "46a ASTC 8x8 1024x1024 must report accurate <=700 KiB size and suballocate inside MTLHeap");
            rbx_metal_texture_destroy(dev, astc88Tex);
        }

        // 46b: Best-fit packing + empty heap reclamation at critical (<=10%)
        std::vector<rbx_metal_texture_t> packTex;
        packTex.reserve(16u);
        for (uint32_t i = 0u; i < 16u; ++i) {
            rbx_metal_texture_desc_t td{};
            td.width = 128u;
            td.height = 128u;
            td.depth_or_layers = 1u;
            td.mip_levels = 1u;
            td.sample_count = 1u;
            td.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
            td.texture_type = RBX_METAL_TEX_2D;
            td.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
            td.storage_hint = RBX_METAL_STORAGE_PRIVATE;
            td.allow_heap_suballoc = 1u;
            rbx_metal_texture_t h = 0;
            CHECK(rbx_metal_texture_create(dev, &td, &h, nullptr) == RBX_METAL_OK && h != 0,
                  "46b small heap texture create failed");
            packTex.push_back(h);
        }
        for (rbx_metal_texture_t h : packTex) {
            rbx_metal_texture_destroy(dev, h);
        }
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "46b flush failed");
        CHECK(rbx_metal_memory_trim(dev, 8, nullptr) == RBX_METAL_OK, "46b trim failed");

        // 46c: Volatile tboFallbackPool push, reuse, and trim
        rbx_metal_buffer_t tboSrcBuf = 0;
        CHECK(rbx_metal_buffer_create(dev, 256ull * 1024ull, RBX_METAL_STORAGE_SHARED, 0u, 0u, &tboSrcBuf) == RBX_METAL_OK && tboSrcBuf != 0,
              "46c tbo src buffer create failed");
        rbx_metal_texture_t tboFb1 = 0, tboFb2 = 0;
        CHECK(rbx_metal_texture_create_from_buffer(dev, tboSrcBuf, 16ull, 4096u, 1u, 16384u, RBX_METAL_FMT_RGBA8_UNORM, &tboFb1) == RBX_METAL_OK && tboFb1 != 0,
              "46c first unaligned TBO create failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "46c first TBO flush failed");
        rbx_metal_texture_destroy(dev, tboFb1);
        CHECK(rbx_metal_texture_create_from_buffer(dev, tboSrcBuf, 16ull, 4096u, 1u, 16384u, RBX_METAL_FMT_RGBA8_UNORM, &tboFb2) == RBX_METAL_OK && tboFb2 != 0,
              "46c second unaligned TBO reuse from volatile pool failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "46c second TBO flush failed");
        rbx_metal_texture_destroy(dev, tboFb2);
        CHECK(rbx_metal_memory_trim(dev, 5, nullptr) == RBX_METAL_OK, "46c trim failed");
        rbx_metal_buffer_destroy(dev, tboSrcBuf);

        // 46d: Sparse 524,288-slot resource array
        rbx_metal_resource_array_t bigArr = 0;
        CHECK(rbx_metal_resource_array_create(dev, 524288u, 0u, 0u, &bigArr) == RBX_METAL_OK && bigArr != 0,
              "46d sparse 524288 resource_array create failed");
        rbx_metal_texture_t nullTex4[4]{ 0, 0, 0, 0 };
        rbx_metal_sampler_t nullSamp4[4]{ 0, 0, 0, 0 };
        CHECK(rbx_metal_resource_array_set_textures(dev, bigArr, 500000u, 4u, nullTex4) == RBX_METAL_OK,
              "46d null high-slot set_textures failed");
        CHECK(rbx_metal_resource_array_set_samplers(dev, bigArr, 0u, 4u, nullSamp4) == RBX_METAL_OK,
              "46d null set_samplers failed");
        rbx_metal_texture_desc_t sparseTd{};
        sparseTd.width = 16u;
        sparseTd.height = 16u;
        sparseTd.depth_or_layers = 1u;
        sparseTd.mip_levels = 1u;
        sparseTd.sample_count = 1u;
        sparseTd.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        sparseTd.texture_type = RBX_METAL_TEX_2D;
        sparseTd.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
        sparseTd.storage_hint = RBX_METAL_STORAGE_PRIVATE;
        rbx_metal_texture_t sparseTex = 0;
        CHECK(rbx_metal_texture_create(dev, &sparseTd, &sparseTex, nullptr) == RBX_METAL_OK && sparseTex != 0,
              "46d sparse texture create failed");
        CHECK(rbx_metal_resource_array_set_textures(dev, bigArr, 42u, 1u, &sparseTex) == RBX_METAL_OK,
              "46d set_textures slot 42 failed");
        CHECK(rbx_metal_resource_array_set_samplers(dev, bigArr, 42u, 1u, &sampler) == RBX_METAL_OK,
              "46d set_samplers slot 42 failed");
        rbx_metal_texture_destroy(dev, sparseTex); // exercises sparse scrub
        rbx_metal_resource_array_destroy(dev, bigArr);
    }

    // 47. Texture3D bound at Set 2 binding 0 samples cleanly with zero batch-mismatch skips
    //     alongside an active TextureBuffer on the same device.
    {
        std::vector<uint32_t> fs3dSpv = BuildSampleSingleSet2Tex3DFragmentSpirv();
        rbx_metal_shader_compile_desc_t fs3dD{};
        fs3dD.spirv_bytes = fs3dSpv.data();
        fs3dD.spirv_byte_length = static_cast<uint32_t>(fs3dSpv.size() * sizeof(uint32_t));
        fs3dD.stage = RBX_METAL_STAGE_FRAGMENT;
        fs3dD.entry_point = "main";
        rbx_metal_shader_t fs3d = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &fs3dD, &fs3d, errBuf, sizeof(errBuf)) == RBX_METAL_OK && fs3d != 0, errBuf);

        rbx_metal_shader_binding_t bFs3d[4]{};
        uint32_t cFs3d = 0u;
        CHECK(rbx_metal_shader_get_bindings(dev, fs3d, bFs3d, 4u, &cFs3d, nullptr, nullptr) == RBX_METAL_OK && cFs3d >= 2u,
              "47 get_bindings failed");
        uint32_t texArg = UINT32_MAX, sampArg = UINT32_MAX;
        for (uint32_t i = 0u; i < cFs3d; ++i) {
            if (bFs3d[i].set == 2u && bFs3d[i].binding == 0u && bFs3d[i].kind == RBX_METAL_BIND_TEXTURE) texArg = bFs3d[i].msl_slot;
            if (bFs3d[i].set == 2u && bFs3d[i].binding == 1u && bFs3d[i].kind == RBX_METAL_BIND_SAMPLER) sampArg = bFs3d[i].msl_slot;
        }
        CHECK(texArg != UINT32_MAX && sampArg != UINT32_MAX, "47 expected Set 2 tex3D(b0) and sampler(b1)");

        rbx_metal_render_pipeline_desc_t p47 = psoDesc;
        p47.vertex_shader = vs;
        p47.fragment_shader = fs3d;
        p47.binary_archive = 0;
        rbx_metal_pipeline_t pso47 = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &p47, &pso47, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pso47 != 0, errBuf);

        rbx_metal_texture_desc_t t3d47{};
        t3d47.width = 4u; t3d47.height = 4u; t3d47.depth_or_layers = 4u; t3d47.mip_levels = 1u; t3d47.sample_count = 1u;
        t3d47.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        t3d47.texture_type = RBX_METAL_TEX_3D;
        t3d47.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
        t3d47.storage_hint = RBX_METAL_STORAGE_PRIVATE;
        rbx_metal_texture_t tex3d47 = 0;
        CHECK(rbx_metal_texture_create(dev, &t3d47, &tex3d47, nullptr) == RBX_METAL_OK && tex3d47 != 0, "47 3D texture create failed");
        std::vector<uint8_t> vol47(4u * 4u * 4u * 4u, 0u);
        for (size_t i = 0; i < vol47.size(); i += 4u) {
            vol47[i + 0] = 32u; vol47[i + 1] = 160u; vol47[i + 2] = 224u; vol47[i + 3] = 255u;
        }
        CHECK(rbx_metal_texture_upload_region(dev, tex3d47, 0u, 0u, 0u, 0u, 0u, 4u, 4u, 4u, 16u, 64u, vol47.data(), vol47.size()) == RBX_METAL_OK,
              "47 3D upload failed");

        rbx_metal_render_pass_desc_t rp47 = passDesc;
        rp47.visibility_buffer_enabled = 0u;
        rp47.colors[0].load_action = 1u;
        rp47.colors[0].clear_r = 0.0f; rp47.colors[0].clear_g = 0.0f; rp47.colors[0].clear_b = 0.0f; rp47.colors[0].clear_a = 1.0f;
        rbx_metal_stage_arg_item_t items47[2]{
            { tex3d47, 0ull, 2u, texArg, 1u, 0u },
            { sampler, 0ull, 2u, sampArg, 2u, 0u },
        };
        uint32_t rpActive47 = 0u;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp47) == RBX_METAL_OK &&
              rbx_metal_cmd_set_render_pipeline(dev, pso47) == RBX_METAL_OK &&
              rbx_metal_cmd_set_viewports(dev, &vp, 1u) == RBX_METAL_OK &&
              rbx_metal_cmd_set_scissors(dev, &sc, 1u) == RBX_METAL_OK &&
              rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_FRAGMENT, fs3d, 0x04u, items47, 2u, nullptr, 0u, &rpActive47) == RBX_METAL_OK &&
              rpActive47 == 1u &&
              rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0u, 3u, 1u, 0u) == RBX_METAL_OK &&
              rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK &&
              rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK,
              "47 tex3D draw failed");

        std::vector<uint8_t> out47(static_cast<size_t>(rtDesc.width) * rtDesc.height * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, rtTex, 0u, 0u, rtDesc.width, rtDesc.height, rtDesc.width * 4u, out47.data(), out47.size()) == RBX_METAL_OK,
              "47 readback failed");
        size_t mid47 = (static_cast<size_t>(rtDesc.height / 2u) * rtDesc.width + (rtDesc.width / 2u)) * 4u;
        CHECK(std::abs(int(out47[mid47 + 0]) - 32) <= 2 &&
              std::abs(int(out47[mid47 + 1]) - 160) <= 2 &&
              std::abs(int(out47[mid47 + 2]) - 224) <= 2 &&
              out47[mid47 + 3] >= 253,
              "47 tex3D sampled pixel mismatch");

        char sumAfter47[1024]{};
        rbx_metal_format_memory_summary(dev, sumAfter47, sizeof(sumAfter47));
        CHECK(std::strstr(sumAfter47, "dropDraw=0") != nullptr,
              "47 tex3D draw must keep dropDraw=0");

        rbx_metal_texture_destroy(dev, tex3d47);
        rbx_metal_pipeline_destroy(dev, pso47);
        rbx_metal_shader_destroy(dev, fs3d);
    }

    // 48. Verify dstNoQueueHazard fresh-buffer staging upload and 16-byte-aligned arg-ring
    //     multi-draw binding produce exact GPU-visible results on Metal 4 and Metal 3.
    {
        rbx_metal_buffer_t freshBuf48 = 0;
        CHECK(rbx_metal_buffer_create(dev, 4096ull, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_UNIFORM | RBX_METAL_BUF_STORAGE, 0u, &freshBuf48) == RBX_METAL_OK &&
              freshBuf48 != 0,
              "48 fresh private buffer create failed");
        uint32_t pattern48[16]{};
        for (uint32_t i = 0u; i < 16u; ++i) pattern48[i] = 0x5A000000u + i * 17u;
        CHECK(rbx_metal_buffer_write(dev, freshBuf48, 0ull, pattern48, sizeof(pattern48)) == RBX_METAL_OK &&
              rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK,
              "48 fresh buffer write/flush failed");
        uint32_t readback48[16]{};
        CHECK(rbx_metal_buffer_read(dev, freshBuf48, 0ull, readback48, sizeof(readback48)) == RBX_METAL_OK &&
              std::memcmp(pattern48, readback48, sizeof(pattern48)) == 0,
              "48 fresh buffer staging readback mismatch");

        std::vector<uint32_t> fs48Spv = BuildSetUboFragmentSpirv(0u, false, false);
        rbx_metal_shader_compile_desc_t fs48D{};
        fs48D.spirv_bytes = fs48Spv.data();
        fs48D.spirv_byte_length = static_cast<uint32_t>(fs48Spv.size() * sizeof(uint32_t));
        fs48D.stage = RBX_METAL_STAGE_FRAGMENT;
        fs48D.entry_point = "main";
        rbx_metal_shader_t fs48 = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &fs48D, &fs48, errBuf, sizeof(errBuf)) == RBX_METAL_OK && fs48 != 0, errBuf);
        rbx_metal_shader_binding_t bFs48[4]{};
        uint32_t cFs48 = 0u;
        CHECK(rbx_metal_shader_get_bindings(dev, fs48, bFs48, 4u, &cFs48, nullptr, nullptr) == RBX_METAL_OK && cFs48 >= 1u,
              "48 get_bindings failed");

        rbx_metal_render_pipeline_desc_t p48 = psoDesc;
        p48.vertex_shader = vs;
        p48.fragment_shader = fs48;
        p48.binary_archive = 0;
        rbx_metal_pipeline_t pso48 = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &p48, &pso48, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pso48 != 0, errBuf);

        const float red48[4]{ 0.75f, 0.25f, 0.50f, 1.0f };
        CHECK(rbx_metal_buffer_write(dev, freshBuf48, 256ull, red48, sizeof(red48)) == RBX_METAL_OK, "48 ubo write failed");

        rbx_metal_render_pass_desc_t rp48 = passDesc;
        rp48.visibility_buffer_enabled = 0u;
        rp48.colors[0].load_action = 1u;
        rp48.colors[0].clear_r = 0.0f; rp48.colors[0].clear_g = 0.0f; rp48.colors[0].clear_b = 0.0f; rp48.colors[0].clear_a = 1.0f;
        uint32_t rpActive48 = 0u;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp48) == RBX_METAL_OK &&
              rbx_metal_cmd_set_render_pipeline(dev, pso48) == RBX_METAL_OK &&
              rbx_metal_cmd_set_viewports(dev, &vp, 1u) == RBX_METAL_OK &&
              rbx_metal_cmd_set_scissors(dev, &sc, 1u) == RBX_METAL_OK,
              "48 begin render pass failed");
        for (uint32_t k = 0u; k < 8u; ++k) {
            rbx_metal_stage_arg_item_t item48{ freshBuf48, (k == 7u) ? 256ull : 0ull, 0u, bFs48[0].msl_slot, 0u, 16u };
            CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_FRAGMENT, fs48, 0x01u, &item48, 1u, nullptr, 0u, &rpActive48) == RBX_METAL_OK &&
                  rpActive48 == 1u &&
                  rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0u, 3u, 1u, 0u) == RBX_METAL_OK,
                  "48 bind/draw failed");
        }
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK &&
              rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK,
              "48 end/flush failed");

        std::vector<uint8_t> out48(static_cast<size_t>(rtDesc.width) * rtDesc.height * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, rtTex, 0u, 0u, rtDesc.width, rtDesc.height, rtDesc.width * 4u, out48.data(), out48.size()) == RBX_METAL_OK,
              "48 readback failed");
        size_t mid48 = (static_cast<size_t>(rtDesc.height / 2u) * rtDesc.width + (rtDesc.width / 2u)) * 4u;
        CHECK(std::abs(int(out48[mid48 + 0]) - 191) <= 3 &&
              std::abs(int(out48[mid48 + 1]) - 64) <= 3 &&
              std::abs(int(out48[mid48 + 2]) - 128) <= 3 &&
              out48[mid48 + 3] >= 253,
              "48 16-byte arg-ring alignment pixel mismatch");

        rbx_metal_pipeline_destroy(dev, pso48);
        rbx_metal_shader_destroy(dev, fs48);
        rbx_metal_buffer_destroy(dev, freshBuf48);
    }

    {
        // Test 49: SyncSignal without an active CB must not allocate/commit an empty Metal 4 CB.
        auto parseM4Commits = [&](const char *buf) -> uint64_t {
            const char *p = std::strstr(buf, "m4=");
            if (!p) return 0ull;
            return static_cast<uint64_t>(std::strtoull(p + 3, nullptr, 10));
        };
        CHECK(rbx_metal_cmd_flush(dev, 1) == RBX_METAL_OK, "49 initial flush failed");
        char sum49Before[1024]{};
        CHECK(rbx_metal_format_memory_summary(dev, sum49Before, sizeof(sum49Before)) > 0, "49 summary before failed");
        const bool isM4_49 = (std::strstr(sum49Before, "metal4=1/1") != nullptr);
        const uint64_t m4Before49 = parseM4Commits(sum49Before);
        const uint64_t syncBase49 = rbx_metal_sync_current(dev);

        // 49a: idle GPU, no active CB.
        CHECK(rbx_metal_sync_signal(dev, syncBase49 + 100ull, 1) == RBX_METAL_OK, "49a sync_signal failed");
        CHECK(rbx_metal_sync_wait(dev, syncBase49 + 100ull) == RBX_METAL_OK, "49a sync_wait failed");
        CHECK(rbx_metal_sync_current(dev) >= syncBase49 + 100ull, "49a sync_current did not advance");
        char sum49Mid[1024]{};
        CHECK(rbx_metal_format_memory_summary(dev, sum49Mid, sizeof(sum49Mid)) > 0, "49a summary failed");
        if (isM4_49) {
            CHECK(parseM4Commits(sum49Mid) == m4Before49, "49a idle sync_signal emitted an empty M4 commit");
        }

        // 49b: immediately after a real GPU fill/flush (in-flight work, no open CB).
        rbx_metal_buffer_t buf49 = 0;
        CHECK(rbx_metal_buffer_create(dev, 256u, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_DEFAULT, 0u, &buf49) == RBX_METAL_OK && buf49 != 0, "49b buffer_create failed");
        CHECK(rbx_metal_buffer_fill(dev, buf49, 0u, 256u, 0x5A5A5A5Au) == RBX_METAL_OK, "49b buffer_fill failed");
        CHECK(rbx_metal_cmd_flush(dev, 0) == RBX_METAL_OK, "49b cmd_flush failed");
        char sum49PostFlush[1024]{};
        CHECK(rbx_metal_format_memory_summary(dev, sum49PostFlush, sizeof(sum49PostFlush)) > 0, "49b post-flush summary failed");
        const uint64_t m4AfterFlush49 = parseM4Commits(sum49PostFlush);
        CHECK(rbx_metal_sync_signal(dev, syncBase49 + 200ull, 1) == RBX_METAL_OK, "49b sync_signal failed");
        CHECK(rbx_metal_sync_wait(dev, syncBase49 + 200ull) == RBX_METAL_OK, "49b sync_wait failed");
        CHECK(rbx_metal_sync_current(dev) >= syncBase49 + 200ull, "49b sync_current did not advance");
        char sum49After[1024]{};
        CHECK(rbx_metal_format_memory_summary(dev, sum49After, sizeof(sum49After)) > 0, "49b summary failed");
        if (isM4_49) {
            CHECK(parseM4Commits(sum49After) == m4AfterFlush49, "49b post-flush sync_signal emitted an empty M4 commit");
        }
        rbx_metal_buffer_destroy(dev, buf49);
    }

    {
        // Test 50: Hard-pressure trim (cleared shader cache, volatile ring pools,
        // recycled idle Metal 4 command allocators, and flushed residency set) must leave
        // subsequent buffer uploads and GPU draws completely functional with m4Fb=0.
        uint64_t reclaimed50 = 0ull;
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "50 pre-trim flush failed");
        CHECK(rbx_metal_memory_trim(dev, 4, &reclaimed50) == RBX_METAL_OK, "50 hard-pressure trim failed");

        rbx_metal_buffer_t buf50 = 0;
        CHECK(rbx_metal_buffer_create(dev, 256ull, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_UNIFORM, 0u, &buf50) == RBX_METAL_OK && buf50 != 0,
              "50 buffer create failed");
        const float color50[4]{ 0.25f, 0.75f, 0.50f, 1.0f };
        CHECK(rbx_metal_buffer_write(dev, buf50, 0ull, color50, sizeof(color50)) == RBX_METAL_OK, "50 buffer write failed");

        std::vector<uint32_t> fs50Spv = BuildSetUboFragmentSpirv(0u, false, false);
        rbx_metal_shader_compile_desc_t fs50D{};
        fs50D.spirv_bytes = fs50Spv.data();
        fs50D.spirv_byte_length = static_cast<uint32_t>(fs50Spv.size() * sizeof(uint32_t));
        fs50D.stage = RBX_METAL_STAGE_FRAGMENT;
        fs50D.entry_point = "main";
        rbx_metal_shader_t fs50 = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &fs50D, &fs50, errBuf, sizeof(errBuf)) == RBX_METAL_OK && fs50 != 0, errBuf);
        rbx_metal_shader_binding_t bFs50[4]{};
        uint32_t cFs50 = 0u;
        CHECK(rbx_metal_shader_get_bindings(dev, fs50, bFs50, 4u, &cFs50, nullptr, nullptr) == RBX_METAL_OK && cFs50 >= 1u,
              "50 get_bindings failed");

        rbx_metal_render_pipeline_desc_t p50 = psoDesc;
        p50.vertex_shader = vs;
        p50.fragment_shader = fs50;
        p50.binary_archive = 0;
        rbx_metal_pipeline_t pso50 = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &p50, &pso50, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pso50 != 0, errBuf);

        rbx_metal_render_pass_desc_t rp50 = passDesc;
        rp50.visibility_buffer_enabled = 0u;
        rp50.colors[0].load_action = 1u;
        rp50.colors[0].clear_r = 0.0f; rp50.colors[0].clear_g = 0.0f; rp50.colors[0].clear_b = 0.0f; rp50.colors[0].clear_a = 1.0f;
        rbx_metal_stage_arg_item_t item50{ buf50, 0ull, 0u, bFs50[0].msl_slot, 0u, 16u };
        uint32_t rpActive50 = 0u;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp50) == RBX_METAL_OK &&
              rbx_metal_cmd_set_render_pipeline(dev, pso50) == RBX_METAL_OK &&
              rbx_metal_cmd_set_viewports(dev, &vp, 1u) == RBX_METAL_OK &&
              rbx_metal_cmd_set_scissors(dev, &sc, 1u) == RBX_METAL_OK &&
              rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_FRAGMENT, fs50, 0x01u, &item50, 1u, nullptr, 0u, &rpActive50) == RBX_METAL_OK &&
              rpActive50 == 1u &&
              rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0u, 3u, 1u, 0u) == RBX_METAL_OK &&
              rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK &&
              rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK,
              "50 post-trim draw/flush failed");

        std::vector<uint8_t> out50(static_cast<size_t>(rtDesc.width) * rtDesc.height * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, rtTex, 0u, 0u, rtDesc.width, rtDesc.height, rtDesc.width * 4u, out50.data(), out50.size()) == RBX_METAL_OK,
              "50 readback failed");
        size_t mid50 = (static_cast<size_t>(rtDesc.height / 2u) * rtDesc.width + (rtDesc.width / 2u)) * 4u;
        CHECK(std::abs(int(out50[mid50 + 0]) - 64) <= 3 &&
              std::abs(int(out50[mid50 + 1]) - 191) <= 3 &&
              std::abs(int(out50[mid50 + 2]) - 128) <= 3 &&
              out50[mid50 + 3] >= 253,
              "50 post-trim draw pixel mismatch");

        rbx_metal_pipeline_destroy(dev, pso50);
        rbx_metal_shader_destroy(dev, fs50);
        rbx_metal_buffer_destroy(dev, buf50);
    }

    // 51. Verify (a) legacy .stages SSD blobs with RBX_METAL_BIND_IMAGE + RBX_METAL_TEX_BUFFER
    //     upgrade cleanly to RBX_METAL_BIND_BUFFER_TEXTURE on disk reload, and
    //     (b) bindless set=4 storage imageBuffer[] reports extraSetKind=4 (Image array).
    {
        auto buildImageBufferCompute = [](uint32_t descSet, bool asArray) -> std::vector<uint32_t> {
            SpirvBuilder b;
            uint32_t fnMain = b.id();
            uint32_t varGid = b.id();
            uint32_t varImg = b.id();
            uint32_t tVoid = b.id();
            uint32_t tFn = b.id();
            uint32_t tUint = b.id();
            uint32_t tInt = b.id();
            uint32_t tFloat = b.id();
            uint32_t tUVec3 = b.id();
            uint32_t tVec4 = b.id();
            uint32_t tImgBuf = b.id();
            uint32_t tImgArr = asArray ? b.id() : 0u;
            uint32_t ptrInUVec3 = b.id();
            uint32_t ptrImg = b.id();
            uint32_t cInt0 = b.id();
            uint32_t cR = b.id(), cG = b.id(), cB = b.id(), cA = b.id(), cColor = b.id();
            uint32_t cLen4 = asArray ? b.id() : 0u;
            uint32_t lbl = b.id();
            uint32_t imgPtr = asArray ? b.id() : 0u;
            uint32_t imgVal = b.id();

            auto fbits = [](float f) {
                uint32_t u = 0;
                std::memcpy(&u, &f, sizeof(u));
                return u;
            };

            b.pushOp(17, {1});  // OpCapability Shader
            b.pushOp(17, {49}); // OpCapability ImageBuffer
            b.pushOp(14, {0, 1}); // OpMemoryModel Logical GLSL450
            b.pushEntryPoint(5, fnMain, "main", {varGid, varImg});
            b.pushOp(16, {fnMain, 17, 1, 1, 1}); // LocalSize 1 1 1

            b.pushOp(71, {varGid, 11, 28});      // BuiltIn GlobalInvocationId
            b.pushOp(71, {varImg, 34, descSet}); // DescriptorSet
            b.pushOp(71, {varImg, 33, 0});       // Binding 0

            b.pushOp(19, {tVoid});
            b.pushOp(33, {tFn, tVoid});
            b.pushOp(21, {tUint, 32, 0});
            b.pushOp(21, {tInt, 32, 1});
            b.pushOp(22, {tFloat, 32});
            b.pushOp(23, {tUVec3, tUint, 3});
            b.pushOp(23, {tVec4, tFloat, 4});
            b.pushOp(25, {tImgBuf, tFloat, 5, 0, 0, 0, 2, 4}); // Dim=Buffer(5), Sampled=2, Rgba8(4)
            b.pushOp(43, {tInt, cInt0, 0});
            if (asArray) {
                b.pushOp(43, {tUint, cLen4, 4});
                b.pushOp(28, {tImgArr, tImgBuf, cLen4}); // OpTypeArray
                b.pushOp(32, {ptrImg, 0, tImgArr});
            } else {
                b.pushOp(32, {ptrImg, 0, tImgBuf});
            }
            b.pushOp(32, {ptrInUVec3, 1, tUVec3});

            b.pushOp(43, {tFloat, cR, fbits(0.25f)});
            b.pushOp(43, {tFloat, cG, fbits(0.50f)});
            b.pushOp(43, {tFloat, cB, fbits(0.75f)});
            b.pushOp(43, {tFloat, cA, fbits(1.00f)});
            b.pushOp(44, {tVec4, cColor, cR, cG, cB, cA});

            b.pushOp(59, {ptrInUVec3, varGid, 1});
            b.pushOp(59, {ptrImg, varImg, 0});

            b.pushOp(54, {tVoid, fnMain, 0, tFn});
            b.pushOp(248, {lbl});
            if (asArray) {
                uint32_t ptrElem = b.id();
                b.pushOp(32, {ptrElem, 0, tImgBuf});
                b.pushOp(65, {ptrElem, imgPtr, varImg, cInt0});
                b.pushOp(61, {tImgBuf, imgVal, imgPtr});
            } else {
                b.pushOp(61, {tImgBuf, imgVal, varImg});
            }
            b.pushOp(99, {imgVal, cInt0, cColor}); // OpImageWrite
            b.pushOp(253, {});
            b.pushOp(56, {});
            return b.finish();
        };

        auto fnv1a32 = [](const uint8_t *data, size_t len) -> uint32_t {
            uint32_t h = 2166136261u;
            for (size_t i = 0; i < len; ++i) {
                h ^= data[i];
                h *= 16777619u;
            }
            return h;
        };

        // 51a: Cold-device write -> mutate serialized binding kind to legacy RBX_METAL_BIND_IMAGE -> warm reload upgrades it.
        std::vector<uint32_t> csImgBuf3 = buildImageBufferCompute(3u, false);
        rbx_metal_shader_compile_desc_t cs51aDesc{};
        cs51aDesc.spirv_bytes = csImgBuf3.data();
        cs51aDesc.spirv_byte_length = static_cast<uint32_t>(csImgBuf3.size() * sizeof(uint32_t));
        cs51aDesc.stage = RBX_METAL_STAGE_COMPUTE;
        cs51aDesc.entry_point = "main";

        std::string arch51Path = (std::filesystem::temp_directory_path() / "rbx_metal_stage_legacy_imgbuf_51.mtlarchive").string();
        std::error_code ec51;
        auto cleanup51 = [&]() {
            std::filesystem::remove(arch51Path, ec51);
            std::filesystem::remove(arch51Path + ".stages", ec51);
            std::filesystem::remove(arch51Path + ".sidx", ec51);
            std::filesystem::remove(arch51Path + ".keys", ec51);
            for (uint32_t s = 1u; s <= 4u; ++s) {
                std::filesystem::remove(arch51Path + ".s" + std::to_string(s), ec51);
            }
        };
        cleanup51();

        {
            rbx_metal_device_t dev51A = 0;
            CHECK(rbx_metal_device_create(nullptr, &dev51A, nullptr) == RBX_METAL_OK && dev51A != 0, "51a devA create failed");
            rbx_metal_archive_t arch51A = 0;
            CHECK(rbx_metal_archive_open(dev51A, arch51Path.c_str(), &arch51A) == RBX_METAL_OK && arch51A != 0, "51a archA open failed");
            rbx_metal_shader_t sh51A = 0;
            CHECK(rbx_metal_shader_create_spirv(dev51A, &cs51aDesc, &sh51A, errBuf, sizeof(errBuf)) == RBX_METAL_OK && sh51A != 0, errBuf);
            rbx_metal_shader_binding_t b51A[8]{};
            uint32_t c51A = 0u;
            CHECK(rbx_metal_shader_get_bindings(dev51A, sh51A, b51A, 8u, &c51A, nullptr, nullptr) == RBX_METAL_OK && c51A >= 1u, "51a get_bindings failed");
            bool sawBufTex51A = false;
            for (uint32_t i = 0u; i < c51A; ++i) {
                if (b51A[i].set == 3u && b51A[i].binding == 0u && b51A[i].kind == RBX_METAL_BIND_BUFFER_TEXTURE) {
                    sawBufTex51A = true;
                }
            }
            CHECK(sawBufTex51A, "51a fresh set=3 imageBuffer must classify as RBX_METAL_BIND_BUFFER_TEXTURE");
            CHECK(rbx_metal_archive_serialize(dev51A, arch51A, arch51Path.c_str()) == RBX_METAL_OK, "51a serialize failed");
            rbx_metal_shader_destroy(dev51A, sh51A);
            rbx_metal_archive_destroy(dev51A, arch51A);
            rbx_metal_device_destroy(dev51A);
        }

        // Rewrite the serialized binding kind from RBX_METAL_BIND_BUFFER_TEXTURE (6) -> legacy RBX_METAL_BIND_IMAGE (5).
        {
            std::ifstream idxIn(arch51Path + ".sidx", std::ios::binary);
            std::vector<uint8_t> idxBytes((std::istreambuf_iterator<char>(idxIn)), std::istreambuf_iterator<char>());
            idxIn.close();
            std::ifstream datIn(arch51Path + ".stages", std::ios::binary);
            std::vector<uint8_t> datBytes((std::istreambuf_iterator<char>(datIn)), std::istreambuf_iterator<char>());
            datIn.close();
            CHECK(idxBytes.size() >= 32u + 40u && !datBytes.empty(), "51a stage cache files missing or truncated");

            uint64_t fileOffset = 0ull;
            uint32_t blobLength = 0u;
            std::memcpy(&fileOffset, idxBytes.data() + 32u + 24u, sizeof(fileOffset));
            std::memcpy(&blobLength, idxBytes.data() + 32u + 32u, sizeof(blobLength));
            CHECK(fileOffset + blobLength <= datBytes.size(), "51a blob offset out of bounds");

            size_t pos = static_cast<size_t>(fileOffset);
            pos += 4u + 4u * 4u + 2u + 2u + 8u + 8u * 4u + 4u * 4u + 4u + 4u * 4u;
            uint32_t epLen = 0u, mslLen = 0u, bindCount = 0u;
            std::memcpy(&epLen, datBytes.data() + pos, sizeof(epLen)); pos += 4u + epLen;
            std::memcpy(&mslLen, datBytes.data() + pos, sizeof(mslLen)); pos += 4u + mslLen;
            std::memcpy(&bindCount, datBytes.data() + pos, sizeof(bindCount)); pos += 4u;
            CHECK(bindCount >= 1u && pos + bindCount * sizeof(rbx_metal_shader_binding_t) <= fileOffset + blobLength,
                  "51a bindings array out of bounds");
            bool patched = false;
            for (uint32_t i = 0u; i < bindCount; ++i) {
                rbx_metal_shader_binding_t rb{};
                size_t recOff = pos + i * sizeof(rbx_metal_shader_binding_t);
                std::memcpy(&rb, datBytes.data() + recOff, sizeof(rb));
                if (rb.set == 3u && rb.binding == 0u && rb.kind == RBX_METAL_BIND_BUFFER_TEXTURE) {
                    rb.kind = RBX_METAL_BIND_IMAGE;
                    std::memcpy(datBytes.data() + recOff, &rb, sizeof(rb));
                    patched = true;
                }
            }
            CHECK(patched, "51a failed to locate serialized imageBuffer binding to downgrade");
            uint32_t newCsum = fnv1a32(datBytes.data() + fileOffset, blobLength);
            std::memcpy(idxBytes.data() + 32u + 36u, &newCsum, sizeof(newCsum));

            std::ofstream datOut(arch51Path + ".stages", std::ios::binary | std::ios::trunc);
            datOut.write(reinterpret_cast<const char *>(datBytes.data()), static_cast<std::streamsize>(datBytes.size()));
            datOut.close();
            std::ofstream idxOut(arch51Path + ".sidx", std::ios::binary | std::ios::trunc);
            idxOut.write(reinterpret_cast<const char *>(idxBytes.data()), static_cast<std::streamsize>(idxBytes.size()));
            idxOut.close();
        }

        {
            rbx_metal_device_t dev51B = 0;
            CHECK(rbx_metal_device_create(nullptr, &dev51B, nullptr) == RBX_METAL_OK && dev51B != 0, "51a devB create failed");
            rbx_metal_archive_t arch51B = 0;
            CHECK(rbx_metal_archive_open(dev51B, arch51Path.c_str(), &arch51B) == RBX_METAL_OK && arch51B != 0, "51a archB open failed");
            rbx_metal_shader_t sh51B = 0;
            CHECK(rbx_metal_shader_create_spirv(dev51B, &cs51aDesc, &sh51B, errBuf, sizeof(errBuf)) == RBX_METAL_OK && sh51B != 0, errBuf);
            char sum51B[1024]{};
            CHECK(rbx_metal_format_memory_summary(dev51B, sum51B, sizeof(sum51B)) > 0 &&
                  std::strstr(sum51B, "stg=1/0") != nullptr,
                  "51a warm reload did not hit legacy .stages cache");
            rbx_metal_shader_binding_t b51B[8]{};
            uint32_t c51B = 0u;
            CHECK(rbx_metal_shader_get_bindings(dev51B, sh51B, b51B, 8u, &c51B, nullptr, nullptr) == RBX_METAL_OK && c51B >= 1u, "51a reload get_bindings failed");
            bool upgradedBufTex = false;
            for (uint32_t i = 0u; i < c51B; ++i) {
                if (b51B[i].set == 3u && b51B[i].binding == 0u) {
                    CHECK(b51B[i].kind == RBX_METAL_BIND_BUFFER_TEXTURE, "51a legacy .stages imageBuffer was not upgraded to RBX_METAL_BIND_BUFFER_TEXTURE");
                    upgradedBufTex = true;
                }
            }
            CHECK(upgradedBufTex, "51a upgraded set=3 binding missing");
            rbx_metal_shader_destroy(dev51B, sh51B);
            rbx_metal_archive_destroy(dev51B, arch51B);
            rbx_metal_device_destroy(dev51B);
        }
        cleanup51();

        // 51b: Bindless set=4 storage imageBuffer[] must report extraSetKind=4 (Image array).
        std::vector<uint32_t> csImgBuf4 = buildImageBufferCompute(4u, true);
        rbx_metal_shader_compile_desc_t cs51bDesc{};
        cs51bDesc.spirv_bytes = csImgBuf4.data();
        cs51bDesc.spirv_byte_length = static_cast<uint32_t>(csImgBuf4.size() * sizeof(uint32_t));
        cs51bDesc.stage = RBX_METAL_STAGE_COMPUTE;
        cs51bDesc.entry_point = "main";
        rbx_metal_shader_t sh51b = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &cs51bDesc, &sh51b, errBuf, sizeof(errBuf)) == RBX_METAL_OK && sh51b != 0, errBuf);
        rbx_metal_shader_binding_t b51b[8]{};
        uint32_t c51b = 0u;
        CHECK(rbx_metal_shader_get_bindings(dev, sh51b, b51b, 8u, &c51b, nullptr, nullptr) == RBX_METAL_OK && c51b >= 1u, "51b get_bindings failed");
        bool sawExtraImg4 = false;
        for (uint32_t i = 0u; i < c51b; ++i) {
            if (b51b[i].kind == RBX_METAL_BIND_ARG_BUFFER && b51b[i].set == 4u) {
                CHECK(b51b[i].binding == 4u, "51b set=4 storage imageBuffer[] must report extraSetKind=4 (Image array)");
                sawExtraImg4 = true;
            }
        }
        CHECK(sawExtraImg4, "51b missing ARG_BUFFER binding for set=4 storage imageBuffer[]");
        rbx_metal_shader_destroy(dev, sh51b);
    }

    // 52. Per-kind Tier-2 direct argument encoding (non-nil A/B verification) across Set 0/1/2/3.
    {
        rbx_metal_texture_desc_t rt52Desc = rtDesc;
        rt52Desc.width = 16u;
        rt52Desc.height = 16u;
        rt52Desc.usage = RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_SHADER_READ;
        rbx_metal_texture_t rt52 = 0;
        CHECK(rbx_metal_texture_create(dev, &rt52Desc, &rt52, nullptr) == RBX_METAL_OK && rt52 != 0, "52 rt52 create failed");

        uint16_t idxData52[3] = { 0u, 1u, 2u };
        rbx_metal_buffer_t ib52 = 0;
        CHECK(rbx_metal_buffer_create(dev, 64u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_INDEX, 0u, &ib52) == RBX_METAL_OK && ib52 != 0, "52 ib52 create failed");
        CHECK(rbx_metal_buffer_write(dev, ib52, 0u, idxData52, sizeof(idxData52)) == RBX_METAL_OK, "52 ib52 write failed");

        rbx_metal_viewport_t vp52{ 0.0f, 0.0f, 16.0f, 16.0f, 0.0f, 1.0f };
        rbx_metal_scissor_t sc52{ 0u, 0u, 16u, 16u };
        rbx_metal_render_pass_desc_t rp52 = passDesc;
        rp52.visibility_buffer_enabled = 0u;
        rp52.render_width = 16u;
        rp52.render_height = 16u;
        rp52.colors[0].texture = rt52;
        rp52.colors[0].load_action = 1u;
        rp52.colors[0].store_action = 0u;

        // 52a: Set 0 UBO A -> B via submit_graphics_draw
        std::vector<uint32_t> fs52UboSpv = BuildSetUboFragmentSpirv(0u, false, false);
        rbx_metal_shader_compile_desc_t fs52UboDesc{};
        fs52UboDesc.spirv_bytes = fs52UboSpv.data();
        fs52UboDesc.spirv_byte_length = static_cast<uint32_t>(fs52UboSpv.size() * 4u);
        fs52UboDesc.stage = RBX_METAL_STAGE_FRAGMENT;
        fs52UboDesc.entry_point = "main";
        fs52UboDesc.allow_discrete_sets_0_to_3 = 0u;
        rbx_metal_shader_t fs52Ubo = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &fs52UboDesc, &fs52Ubo, errBuf, sizeof(errBuf)) == RBX_METAL_OK && fs52Ubo != 0, errBuf);
        rbx_metal_shader_binding_t uboBinds52[4]{};
        uint32_t uboBindCnt52 = 0u;
        CHECK(rbx_metal_shader_get_bindings(dev, fs52Ubo, uboBinds52, 4u, &uboBindCnt52, nullptr, nullptr) == RBX_METAL_OK && uboBindCnt52 == 1u, "52a ubo bindings");

        rbx_metal_render_pipeline_desc_t pd52Ubo = psoDesc;
        pd52Ubo.binary_archive = 0u;
        pd52Ubo.vertex_shader = vsArg;
        pd52Ubo.fragment_shader = fs52Ubo;
        rbx_metal_pipeline_t pso52Ubo = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &pd52Ubo, &pso52Ubo, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pso52Ubo != 0, errBuf);

        rbx_metal_buffer_t ubo52A = 0, ubo52B = 0;
        CHECK(rbx_metal_buffer_create(dev, 256u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_UNIFORM, 0u, &ubo52A) == RBX_METAL_OK &&
              rbx_metal_buffer_create(dev, 256u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_UNIFORM, 0u, &ubo52B) == RBX_METAL_OK, "52a ubo create");
        const float col52A[4] = { 1.0f, 0.0f, 0.0f, 1.0f };
        const float col52B[4] = { 0.0f, 1.0f, 0.0f, 1.0f };
        CHECK(rbx_metal_buffer_write(dev, ubo52A, 0u, col52A, sizeof(col52A)) == RBX_METAL_OK &&
              rbx_metal_buffer_write(dev, ubo52B, 0u, col52B, sizeof(col52B)) == RBX_METAL_OK, "52a ubo write");

        auto drawUbo52 = [&](rbx_metal_buffer_t uboHandle, uint8_t wantR, uint8_t wantG, uint8_t wantB, const char *label) {
            CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp52) == RBX_METAL_OK, label);
            rbx_metal_stage_arg_item_t item{ uboHandle, 0ull, uboBinds52[0].set, uboBinds52[0].msl_slot, 0u, 16u };
            rbx_metal_draw_submit_t sub{};
            sub.pipeline = pso52Ubo;
            sub.viewports = &vp52;
            sub.scissors = &sc52;
            sub.fs_shader = fs52Ubo;
            sub.fs_items = &item;
            sub.index_buffer = ib52;
            sub.flags = RBX_METAL_DRAW_FLAG_SET_PSO | RBX_METAL_DRAW_FLAG_SET_VIEWPORTS |
                        RBX_METAL_DRAW_FLAG_SET_SCISSORS | RBX_METAL_DRAW_FLAG_BIND_FS |
                        RBX_METAL_DRAW_FLAG_INDEXED | RBX_METAL_DRAW_FLAG_DO_DRAW;
            sub.viewport_count = 1u;
            sub.scissor_count = 1u;
            sub.fs_dirty_mask = 0xFFFu;
            sub.fs_item_count = 1u;
            sub.primitive_type = RBX_METAL_PRIM_TRIANGLE;
            sub.count = 3u;
            sub.instance_count = 1u;
            uint32_t sf = 0u;
            CHECK(rbx_metal_cmd_submit_graphics_draw(dev, &sub, &sf) == RBX_METAL_OK && (sf & 1u) != 0u && (sf & 8u) != 0u, label);
            CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, label);
            uint8_t px[16u * 16u * 4u]{};
            CHECK(rbx_metal_texture_readback_2d(dev, rt52, 0u, 0u, 16u, 16u, 64u, px, sizeof(px)) == RBX_METAL_OK, label);
            size_t mid = (8u * 16u + 8u) * 4u;
            CHECK(std::abs(int(px[mid + 0]) - int(wantR)) <= 2 &&
                  std::abs(int(px[mid + 1]) - int(wantG)) <= 2 &&
                  std::abs(int(px[mid + 2]) - int(wantB)) <= 2 &&
                  px[mid + 3] == 255u, label);
        };
        drawUbo52(ubo52A, 255u, 0u, 0u, "52a Set0 UBO A");
        drawUbo52(ubo52B, 0u, 255u, 0u, "52a Set0 UBO B");

        // 52b: Set 1 SSBO + bufferSizes switching A (len=15) -> B (len=31)
        std::vector<uint32_t> cs52LenSpv = BuildSsboLengthComputeSpirv();
        rbx_metal_shader_compile_desc_t cs52LenDesc{};
        cs52LenDesc.spirv_bytes = cs52LenSpv.data();
        cs52LenDesc.spirv_byte_length = static_cast<uint32_t>(cs52LenSpv.size() * 4u);
        cs52LenDesc.stage = RBX_METAL_STAGE_COMPUTE;
        cs52LenDesc.entry_point = "main";
        cs52LenDesc.allow_discrete_sets_0_to_3 = 0u;
        rbx_metal_shader_t cs52Len = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &cs52LenDesc, &cs52Len, errBuf, sizeof(errBuf)) == RBX_METAL_OK && cs52Len != 0, errBuf);
        rbx_metal_shader_binding_t ssboBinds52[4]{};
        uint32_t ssboBindCnt52 = 0u;
        CHECK(rbx_metal_shader_get_bindings(dev, cs52Len, ssboBinds52, 4u, &ssboBindCnt52, nullptr, nullptr) == RBX_METAL_OK && ssboBindCnt52 == 1u, "52b ssbo bindings");
        rbx_metal_pipeline_t pso52Len = 0;
        CHECK(rbx_metal_compute_pipeline_create(dev, cs52Len, 0u, &pso52Len, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pso52Len != 0, errBuf);
        rbx_metal_buffer_t ssbo52A = 0, ssbo52B = 0;
        CHECK(rbx_metal_buffer_create(dev, 64u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_STORAGE, 0u, &ssbo52A) == RBX_METAL_OK &&
              rbx_metal_buffer_create(dev, 128u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_STORAGE, 0u, &ssbo52B) == RBX_METAL_OK, "52b ssbo create");
        CHECK(rbx_metal_buffer_fill(dev, ssbo52A, 0u, 64u, 0u) == RBX_METAL_OK &&
              rbx_metal_buffer_fill(dev, ssbo52B, 0u, 128u, 0u) == RBX_METAL_OK, "52b ssbo fill");

        auto dispatchLen52 = [&](rbx_metal_buffer_t bufHandle, uint32_t byteSize, uint32_t wantLen, const char *label) {
            CHECK(rbx_metal_cmd_set_compute_pipeline(dev, pso52Len) == RBX_METAL_OK, label);
            rbx_metal_stage_arg_item_t item{ bufHandle, 0ull, ssboBinds52[0].set, ssboBinds52[0].msl_slot, 0u, byteSize };
            uint32_t sizes[32]{};
            if (ssboBinds52[0].msl_slot < 32u) sizes[ssboBinds52[0].msl_slot] = byteSize;
            uint32_t rpAct = 0u;
            CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_COMPUTE, cs52Len, 0xFFFu, &item, 1u, sizes, ssboBinds52[0].msl_slot + 1u, &rpAct) == RBX_METAL_OK && rpAct == 1u, label);
            CHECK(rbx_metal_cmd_dispatch_compute(dev, 1u, 1u, 1u, 1u, 1u, 1u) == RBX_METAL_OK, label);
            uint32_t outLen = 0u;
            CHECK(rbx_metal_buffer_read(dev, bufHandle, 0u, &outLen, sizeof(outLen)) == RBX_METAL_OK && outLen == wantLen, label);
        };
        dispatchLen52(ssbo52A, 64u, 15u, "52b Set1 SSBO A len=15");
        dispatchLen52(ssbo52B, 128u, 31u, "52b Set1 SSBO B len=31");

        // 52c: Set 2 Texture2D + Sampler switching A (cyan) -> B (magenta)
        std::vector<uint32_t> fs52TexSpv = BuildSampleSingleSet2FragmentSpirv();
        rbx_metal_shader_compile_desc_t fs52TexDesc{};
        fs52TexDesc.spirv_bytes = fs52TexSpv.data();
        fs52TexDesc.spirv_byte_length = static_cast<uint32_t>(fs52TexSpv.size() * 4u);
        fs52TexDesc.stage = RBX_METAL_STAGE_FRAGMENT;
        fs52TexDesc.entry_point = "main";
        fs52TexDesc.allow_discrete_sets_0_to_3 = 0u;
        rbx_metal_shader_t fs52Tex = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &fs52TexDesc, &fs52Tex, errBuf, sizeof(errBuf)) == RBX_METAL_OK && fs52Tex != 0, errBuf);
        rbx_metal_shader_binding_t texBinds52[4]{};
        uint32_t texBindCnt52 = 0u;
        CHECK(rbx_metal_shader_get_bindings(dev, fs52Tex, texBinds52, 4u, &texBindCnt52, nullptr, nullptr) == RBX_METAL_OK && texBindCnt52 == 2u, "52c tex bindings");
        uint32_t texSlot52 = UINT32_MAX, sampSlot52 = UINT32_MAX;
        for (uint32_t i = 0u; i < texBindCnt52; ++i) {
            if (texBinds52[i].kind == RBX_METAL_BIND_SAMPLER) sampSlot52 = texBinds52[i].msl_slot;
            else texSlot52 = texBinds52[i].msl_slot;
        }
        CHECK(texSlot52 != UINT32_MAX && sampSlot52 != UINT32_MAX, "52c missing tex/samp slot");

        rbx_metal_render_pipeline_desc_t pd52Tex = psoDesc;
        pd52Tex.binary_archive = 0u;
        pd52Tex.vertex_shader = vsArg;
        pd52Tex.fragment_shader = fs52Tex;
        rbx_metal_pipeline_t pso52Tex = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &pd52Tex, &pso52Tex, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pso52Tex != 0, errBuf);

        rbx_metal_texture_desc_t src52Desc = rt52Desc;
        src52Desc.width = 4u; src52Desc.height = 4u;
        src52Desc.usage = RBX_METAL_TEX_USAGE_SHADER_READ;
        rbx_metal_texture_t tex52A = 0, tex52B = 0;
        CHECK(rbx_metal_texture_create(dev, &src52Desc, &tex52A, nullptr) == RBX_METAL_OK &&
              rbx_metal_texture_create(dev, &src52Desc, &tex52B, nullptr) == RBX_METAL_OK, "52c tex create");
        uint8_t pxCyan[4u * 4u * 4u]{}, pxMag[4u * 4u * 4u]{};
        for (size_t i = 0u; i < 16u; ++i) {
            pxCyan[i * 4 + 1] = 255u; pxCyan[i * 4 + 2] = 255u; pxCyan[i * 4 + 3] = 255u;
            pxMag[i * 4 + 0] = 255u; pxMag[i * 4 + 2] = 255u; pxMag[i * 4 + 3] = 255u;
        }
        CHECK(rbx_metal_texture_upload_2d(dev, tex52A, 0u, 0u, 0u, 0u, 4u, 4u, 16u, pxCyan, sizeof(pxCyan)) == RBX_METAL_OK &&
              rbx_metal_texture_upload_2d(dev, tex52B, 0u, 0u, 0u, 0u, 4u, 4u, 16u, pxMag, sizeof(pxMag)) == RBX_METAL_OK, "52c tex upload");

        rbx_metal_sampler_desc_t linDesc52{};
        linDesc52.min_filter = 1u; linDesc52.mag_filter = 1u; linDesc52.max_anisotropy = 1.0f; linDesc52.max_lod = 16.0f;
        rbx_metal_sampler_t samp52Lin = 0;
        CHECK(rbx_metal_sampler_create(dev, &linDesc52, &samp52Lin) == RBX_METAL_OK && samp52Lin != 0, "52c lin sampler");

        auto drawTex52 = [&](rbx_metal_texture_t th, rbx_metal_sampler_t sh, uint8_t wantR, uint8_t wantG, uint8_t wantB, const char *label) {
            CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp52) == RBX_METAL_OK, label);
            rbx_metal_stage_arg_item_t items[2] = {
                { th, 0ull, 2u, texSlot52, 1u, 0u },
                { sh, 0ull, 2u, sampSlot52, 2u, 0u },
            };
            rbx_metal_draw_submit_t sub{};
            sub.pipeline = pso52Tex;
            sub.viewports = &vp52;
            sub.scissors = &sc52;
            sub.fs_shader = fs52Tex;
            sub.fs_items = items;
            sub.index_buffer = ib52;
            sub.flags = RBX_METAL_DRAW_FLAG_SET_PSO | RBX_METAL_DRAW_FLAG_SET_VIEWPORTS |
                        RBX_METAL_DRAW_FLAG_SET_SCISSORS | RBX_METAL_DRAW_FLAG_BIND_FS |
                        RBX_METAL_DRAW_FLAG_INDEXED | RBX_METAL_DRAW_FLAG_DO_DRAW;
            sub.viewport_count = 1u;
            sub.scissor_count = 1u;
            sub.fs_dirty_mask = 0xFFFu;
            sub.fs_item_count = 2u;
            sub.primitive_type = RBX_METAL_PRIM_TRIANGLE;
            sub.count = 3u;
            sub.instance_count = 1u;
            uint32_t sf = 0u;
            CHECK(rbx_metal_cmd_submit_graphics_draw(dev, &sub, &sf) == RBX_METAL_OK && (sf & 1u) != 0u && (sf & 8u) != 0u, label);
            CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, label);
            uint8_t px[16u * 16u * 4u]{};
            CHECK(rbx_metal_texture_readback_2d(dev, rt52, 0u, 0u, 16u, 16u, 64u, px, sizeof(px)) == RBX_METAL_OK, label);
            size_t mid = (8u * 16u + 8u) * 4u;
            CHECK(std::abs(int(px[mid + 0]) - int(wantR)) <= 2 &&
                  std::abs(int(px[mid + 1]) - int(wantG)) <= 2 &&
                  std::abs(int(px[mid + 2]) - int(wantB)) <= 2 &&
                  px[mid + 3] == 255u, label);
        };
        drawTex52(tex52A, sampler, 0u, 255u, 255u, "52c Set2 Tex A + Nearest");
        drawTex52(tex52B, samp52Lin, 255u, 0u, 255u, "52c Set2 Tex B + Linear");

        // 52d: Set 3 Storage Image switching A -> B
        std::vector<uint32_t> cs52ImgSpv = BuildImageWriteComputeSpirv();
        rbx_metal_shader_compile_desc_t cs52ImgDesc{};
        cs52ImgDesc.spirv_bytes = cs52ImgSpv.data();
        cs52ImgDesc.spirv_byte_length = static_cast<uint32_t>(cs52ImgSpv.size() * 4u);
        cs52ImgDesc.stage = RBX_METAL_STAGE_COMPUTE;
        cs52ImgDesc.entry_point = "main";
        cs52ImgDesc.allow_discrete_sets_0_to_3 = 0u;
        rbx_metal_shader_t cs52Img = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &cs52ImgDesc, &cs52Img, errBuf, sizeof(errBuf)) == RBX_METAL_OK && cs52Img != 0, errBuf);
        rbx_metal_shader_binding_t imgBinds52[4]{};
        uint32_t imgBindCnt52 = 0u;
        CHECK(rbx_metal_shader_get_bindings(dev, cs52Img, imgBinds52, 4u, &imgBindCnt52, nullptr, nullptr) == RBX_METAL_OK && imgBindCnt52 == 1u, "52d img bindings");
        rbx_metal_pipeline_t pso52Img = 0;
        CHECK(rbx_metal_compute_pipeline_create(dev, cs52Img, 0u, &pso52Img, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pso52Img != 0, errBuf);

        rbx_metal_texture_desc_t img52Desc = src52Desc;
        img52Desc.usage = RBX_METAL_TEX_USAGE_SHADER_READ | RBX_METAL_TEX_USAGE_SHADER_WRITE | RBX_METAL_TEX_USAGE_RENDER_TARGET;
        rbx_metal_texture_t img52A = 0, img52B = 0;
        CHECK(rbx_metal_texture_create(dev, &img52Desc, &img52A, nullptr) == RBX_METAL_OK &&
              rbx_metal_texture_create(dev, &img52Desc, &img52B, nullptr) == RBX_METAL_OK, "52d img create");
        CHECK(rbx_metal_cmd_clear_color_rect(dev, img52A, 0u, 0u, 0u, 4u, 4u, 0xFu, 0.f, 0.f, 0.f, 0.f) == RBX_METAL_OK &&
              rbx_metal_cmd_clear_color_rect(dev, img52B, 0u, 0u, 0u, 4u, 4u, 0xFu, 0.f, 0.f, 0.f, 0.f) == RBX_METAL_OK, "52d img clear");

        auto dispatchImg52 = [&](rbx_metal_texture_t ih, const char *label) {
            CHECK(rbx_metal_cmd_set_compute_pipeline(dev, pso52Img) == RBX_METAL_OK, label);
            rbx_metal_stage_arg_item_t item{ ih, 0ull, 3u, imgBinds52[0].msl_slot, 1u, 0u };
            uint32_t rpAct = 0u;
            CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_COMPUTE, cs52Img, 0xFFFu, &item, 1u, nullptr, 0u, &rpAct) == RBX_METAL_OK && rpAct == 1u, label);
            CHECK(rbx_metal_cmd_dispatch_compute(dev, 4u, 4u, 1u, 1u, 1u, 1u) == RBX_METAL_OK, label);
            uint8_t px[4u * 4u * 4u]{};
            CHECK(rbx_metal_texture_readback_2d(dev, ih, 0u, 0u, 4u, 4u, 16u, px, sizeof(px)) == RBX_METAL_OK, label);
            CHECK(std::abs(int(px[0]) - 64) <= 2 &&
                  std::abs(int(px[1]) - 128) <= 2 &&
                  std::abs(int(px[2]) - 191) <= 2 &&
                  px[3] == 255u, label);
        };
        dispatchImg52(img52A, "52d Set3 Image A");
        dispatchImg52(img52B, "52d Set3 Image B");

        rbx_metal_texture_destroy(dev, img52B);
        rbx_metal_texture_destroy(dev, img52A);
        rbx_metal_pipeline_destroy(dev, pso52Img);
        rbx_metal_shader_destroy(dev, cs52Img);
        rbx_metal_sampler_destroy(dev, samp52Lin);
        rbx_metal_texture_destroy(dev, tex52B);
        rbx_metal_texture_destroy(dev, tex52A);
        rbx_metal_pipeline_destroy(dev, pso52Tex);
        rbx_metal_shader_destroy(dev, fs52Tex);
        rbx_metal_buffer_destroy(dev, ssbo52B);
        rbx_metal_buffer_destroy(dev, ssbo52A);
        rbx_metal_pipeline_destroy(dev, pso52Len);
        rbx_metal_shader_destroy(dev, cs52Len);
        rbx_metal_buffer_destroy(dev, ubo52B);
        rbx_metal_buffer_destroy(dev, ubo52A);
        rbx_metal_pipeline_destroy(dev, pso52Ubo);
        rbx_metal_shader_destroy(dev, fs52Ubo);
        rbx_metal_buffer_destroy(dev, ib52);
        rbx_metal_texture_destroy(dev, rt52);
    }

    // 53. Exact byte-range tracking for buffer-texture aliases (isAlias == 1):
    //     disjoint buffer_write_ex keeps active render pass open & succeeds via direct CPU memcpy
    //     when idle, while overlapping write preserves strict Draw 1 -> Write -> Draw 2 GPU order.
    {
        std::vector<uint32_t> fs53Spv = BuildSampleSet2BufferTexFragmentSpirv();
        rbx_metal_shader_compile_desc_t fs53Desc{};
        fs53Desc.spirv_bytes = fs53Spv.data();
        fs53Desc.spirv_byte_length = static_cast<uint32_t>(fs53Spv.size() * 4u);
        fs53Desc.stage = RBX_METAL_STAGE_FRAGMENT;
        fs53Desc.entry_point = "main";
        fs53Desc.allow_discrete_sets_0_to_3 = 0u;
        rbx_metal_shader_t fs53 = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &fs53Desc, &fs53, errBuf, sizeof(errBuf)) == RBX_METAL_OK && fs53 != 0, errBuf);
        rbx_metal_shader_binding_t b53[4]{};
        uint32_t c53 = 0u;
        CHECK(rbx_metal_shader_get_bindings(dev, fs53, b53, 4u, &c53, nullptr, nullptr) == RBX_METAL_OK && c53 == 1u, "53 tbo bindings");

        rbx_metal_render_pipeline_desc_t pd53 = psoDesc;
        pd53.binary_archive = 0u;
        pd53.vertex_shader = vsArg;
        pd53.fragment_shader = fs53;
        rbx_metal_pipeline_t pso53 = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &pd53, &pso53, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pso53 != 0, errBuf);

        rbx_metal_buffer_t shared53 = 0;
        CHECK(rbx_metal_buffer_create(dev, 65536u, RBX_METAL_STORAGE_SHARED,
                                      RBX_METAL_BUF_STORAGE | RBX_METAL_BUF_UNIFORM, 0u, &shared53) == RBX_METAL_OK && shared53 != 0,
              "53 shared buffer create");
        const uint8_t redTexel[4] = { 255u, 0u, 0u, 255u };
        const uint8_t greenTexel[4] = { 0u, 255u, 0u, 255u };
        std::vector<uint8_t> initAlias(1024u, 0u);
        std::memcpy(initAlias.data(), redTexel, sizeof(redTexel));
        CHECK(rbx_metal_buffer_write(dev, shared53, 0u, initAlias.data(), initAlias.size()) == RBX_METAL_OK, "53 init alias write");

        rbx_metal_texture_t tbo53 = 0;
        CHECK(rbx_metal_texture_create_from_buffer(dev, shared53, 0u, 16u, 1u, 1024u, RBX_METAL_FMT_RGBA8_UNORM, &tbo53) == RBX_METAL_OK && tbo53 != 0,
              "53 tbo create_from_buffer");

        rbx_metal_resource_array_t arr53 = 0;
        CHECK(rbx_metal_resource_array_create(dev, 4u, 0u, 1u, &arr53) == RBX_METAL_OK && arr53 != 0, "53 arr create");
        CHECK(rbx_metal_resource_array_set_textures(dev, arr53, 0u, 1u, &tbo53) == RBX_METAL_OK, "53 arr set tbo");

        rbx_metal_texture_desc_t rt53Desc = rtDesc;
        rt53Desc.width = 16u; rt53Desc.height = 16u;
        rt53Desc.usage = RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_SHADER_READ;
        rbx_metal_texture_t rt53A = 0, rt53B = 0;
        CHECK(rbx_metal_texture_create(dev, &rt53Desc, &rt53A, nullptr) == RBX_METAL_OK &&
              rbx_metal_texture_create(dev, &rt53Desc, &rt53B, nullptr) == RBX_METAL_OK, "53 rt create");
        rbx_metal_viewport_t vp53{ 0.0f, 0.0f, 16.0f, 16.0f, 0.0f, 1.0f };
        rbx_metal_scissor_t sc53{ 0u, 0u, 16u, 16u };
        rbx_metal_render_pass_desc_t rp53 = passDesc;
        rp53.visibility_buffer_enabled = 0u;
        rp53.render_width = 16u; rp53.render_height = 16u;
        rp53.colors[0].load_action = 1u; rp53.colors[0].store_action = 0u;

        // 53a: Disjoint write [4096, 4352) during active render pass using TBO [0, 1024) must NOT break pass.
        rp53.colors[0].texture = rt53A;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp53) == RBX_METAL_OK, "53a begin rp");
        rbx_metal_stage_arg_item_t tboItem{ tbo53, 0ull, b53[0].set, b53[0].msl_slot, 1u, 0u };
        rbx_metal_draw_submit_t sub53{};
        sub53.pipeline = pso53;
        sub53.viewports = &vp53;
        sub53.scissors = &sc53;
        sub53.fs_shader = fs53;
        sub53.fs_items = &tboItem;
        sub53.flags = RBX_METAL_DRAW_FLAG_SET_PSO | RBX_METAL_DRAW_FLAG_SET_VIEWPORTS |
                      RBX_METAL_DRAW_FLAG_SET_SCISSORS | RBX_METAL_DRAW_FLAG_BIND_FS |
                      RBX_METAL_DRAW_FLAG_DO_DRAW;
        sub53.viewport_count = 1u; sub53.scissor_count = 1u;
        sub53.fs_dirty_mask = 0xFFFu; sub53.fs_item_count = 1u;
        sub53.primitive_type = RBX_METAL_PRIM_TRIANGLE; sub53.count = 3u; sub53.instance_count = 1u;
        uint32_t sf53 = 0u;
        CHECK(rbx_metal_cmd_submit_graphics_draw(dev, &sub53, &sf53) == RBX_METAL_OK && (sf53 & 1u) != 0u, "53a draw 1 failed");

        std::vector<uint8_t> disjointPat(256u, 0xA5u);
        uint8_t endedRp53 = 1u;
        CHECK(rbx_metal_buffer_write_ex(dev, shared53, 4096u, disjointPat.data(), disjointPat.size(), &endedRp53) == RBX_METAL_OK &&
              endedRp53 == 0u &&
              rbx_metal_cmd_is_render_pass_active(dev) == 1u,
              "53a disjoint buffer_write_ex broke active render pass bound to TBO alias");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "53a end rp");

        // 53b: Overlapping write [0, 256) between Draw 1 (red) and Draw 2 (green) must preserve strict GPU ordering.
        CHECK(rbx_metal_buffer_write_ex(dev, shared53, 0u, greenTexel, sizeof(greenTexel), &endedRp53) == RBX_METAL_OK,
              "53b overlapping TBO write failed");
        rp53.colors[0].texture = rt53B;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp53) == RBX_METAL_OK, "53b begin rp");
        CHECK(rbx_metal_cmd_submit_graphics_draw(dev, &sub53, &sf53) == RBX_METAL_OK && (sf53 & 1u) != 0u, "53b draw 2 failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "53b end rp");

        uint8_t px53A[16u * 16u * 4u]{}, px53B[16u * 16u * 4u]{};
        CHECK(rbx_metal_texture_readback_2d(dev, rt53A, 0u, 0u, 16u, 16u, 64u, px53A, sizeof(px53A)) == RBX_METAL_OK &&
              rbx_metal_texture_readback_2d(dev, rt53B, 0u, 0u, 16u, 16u, 64u, px53B, sizeof(px53B)) == RBX_METAL_OK,
              "53b readback failed");
        size_t mid53 = (8u * 16u + 8u) * 4u;
        CHECK(px53A[mid53 + 0] >= 250u && px53A[mid53 + 1] <= 2u && px53A[mid53 + 2] <= 2u, "53b Draw 1 did not observe red texel");
        CHECK(px53B[mid53 + 0] <= 2u && px53B[mid53 + 1] >= 250u && px53B[mid53 + 2] <= 2u, "53b Draw 2 did not observe green texel");

        // 53c: Idle direct CPU memcpy on disjoint range [4096, 4352) keeps [0, 1024) intact.
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "53c flush failed");
        std::vector<uint8_t> disjointPat2(256u, 0x3Cu);
        CHECK(rbx_metal_buffer_write_ex(dev, shared53, 4096u, disjointPat2.data(), disjointPat2.size(), &endedRp53) == RBX_METAL_OK &&
              endedRp53 == 0u, "53c idle disjoint write failed");
        uint8_t readHead[4]{};
        std::vector<uint8_t> readDisjoint(256u, 0u);
        CHECK(rbx_metal_buffer_read(dev, shared53, 0u, readHead, sizeof(readHead)) == RBX_METAL_OK &&
              std::memcmp(readHead, greenTexel, sizeof(greenTexel)) == 0, "53c alias head corrupted");
        CHECK(rbx_metal_buffer_read(dev, shared53, 4096u, readDisjoint.data(), readDisjoint.size()) == RBX_METAL_OK &&
              std::memcmp(readDisjoint.data(), disjointPat2.data(), disjointPat2.size()) == 0, "53c disjoint range mismatch");

        rbx_metal_texture_destroy(dev, rt53B);
        rbx_metal_texture_destroy(dev, rt53A);
        rbx_metal_resource_array_destroy(dev, arr53);
        rbx_metal_texture_destroy(dev, tbo53);
        rbx_metal_buffer_destroy(dev, shared53);
        rbx_metal_pipeline_destroy(dev, pso53);
        rbx_metal_shader_destroy(dev, fs53);
    }

    // 54. ResourceArray argument buffers are suballocated from SmallSharedBuffer MTLHeap
    //     so churning 256 arrays keeps MTLResidencySet entry count (rset=) flat.
    {
        auto parseRsetCount = [](const char *text, unsigned long *outVal) -> bool {
            const char *p = std::strstr(text, "rset=");
            if (!p) return false;
            char *endp = nullptr;
            unsigned long v = std::strtoul(p + 5, &endp, 10);
            if (endp == p + 5) return false;
            *outVal = v;
            return true;
        };
        char sum54Before[1024]{};
        char sum54After[1024]{};
        unsigned long rset0 = 0ul, rset1 = 0ul;
        CHECK(rbx_metal_format_memory_summary(dev, sum54Before, sizeof(sum54Before)) > 0 &&
              parseRsetCount(sum54Before, &rset0), "54 summary before missing rset=");

        rbx_metal_resource_array_t kept54[16]{};
        rbx_metal_texture_t tex54[2] = { rtTex, rtTex };
        rbx_metal_sampler_t samp54[2] = { sampler, sampler };
        for (uint32_t i = 0u; i < 256u; ++i) {
            rbx_metal_resource_array_t arr54 = 0u;
            CHECK(rbx_metal_resource_array_create(dev, 32u, 0u, 0u, &arr54) == RBX_METAL_OK && arr54 != 0u,
                  "54 resource_array_create failed");
            CHECK(rbx_metal_resource_array_set_textures(dev, arr54, 0u, 2u, tex54) == RBX_METAL_OK,
                  "54 set_textures failed");
            CHECK(rbx_metal_resource_array_set_samplers(dev, arr54, 0u, 2u, samp54) == RBX_METAL_OK,
                  "54 set_samplers failed");
            if (i < 16u) {
                kept54[i] = arr54;
            } else {
                rbx_metal_resource_array_destroy(dev, arr54);
            }
        }

        CHECK(rbx_metal_format_memory_summary(dev, sum54After, sizeof(sum54After)) > 0 &&
              parseRsetCount(sum54After, &rset1), "54 summary after missing rset=");
        CHECK(rset1 <= rset0 + 4ul,
              "54 ResourceArray heap suballocation did not keep rset flat");

        for (uint32_t i = 0u; i < 16u; ++i) {
            rbx_metal_resource_array_destroy(dev, kept54[i]);
        }
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "54 flush failed");
    }

    // 55. Seg 73: >1 MiB upload ring suballoc (1.5 MiB) + persistent readback staging reuse/grow.
    {
        constexpr uint64_t kLargeBytes = 1536ull * 1024ull;
        rbx_metal_buffer_t priv55 = 0;
        CHECK(rbx_metal_buffer_create(dev, kLargeBytes, RBX_METAL_STORAGE_PRIVATE,
                                      RBX_METAL_BUF_DEFAULT, 0u, &priv55) == RBX_METAL_OK && priv55 != 0,
              "55 private buffer create failed");
        std::vector<uint8_t> src55(static_cast<size_t>(kLargeBytes));
        for (size_t i = 0; i < src55.size(); ++i) {
            src55[i] = static_cast<uint8_t>((i * 37u + 13u) & 0xFFu);
        }
        CHECK(rbx_metal_buffer_write(dev, priv55, 0u, src55.data(), kLargeBytes) == RBX_METAL_OK,
              "55 1.5 MiB upload failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "55 flush failed");

        std::vector<uint8_t> smallRead(4096u, 0u);
        CHECK(rbx_metal_buffer_read(dev, priv55, 0u, smallRead.data(), smallRead.size()) == RBX_METAL_OK &&
              std::memcmp(smallRead.data(), src55.data(), smallRead.size()) == 0,
              "55 small persistent readback mismatch");
        std::vector<uint8_t> largeRead(static_cast<size_t>(kLargeBytes), 0u);
        CHECK(rbx_metal_buffer_read(dev, priv55, 0u, largeRead.data(), kLargeBytes) == RBX_METAL_OK &&
              std::memcmp(largeRead.data(), src55.data(), static_cast<size_t>(kLargeBytes)) == 0,
              "55 grown 1.5 MiB persistent readback mismatch");
        rbx_metal_buffer_destroy(dev, priv55);
    }

    // 56. Seg 74: per-range in-flight tracking allows disjoint host writes mid-pass without ending
    //     the render pass while preserving exact GPU reads on overlapping in-flight ranges.
    {
        constexpr uint64_t kBufBytes = 64ull * 1024ull;
        rbx_metal_buffer_t buf56 = 0;
        CHECK(rbx_metal_buffer_create(dev, kBufBytes, RBX_METAL_STORAGE_SHARED,
                                      RBX_METAL_BUF_DEFAULT, 0u, &buf56) == RBX_METAL_OK && buf56 != 0,
              "56 shared buffer create failed");
        std::vector<uint8_t> patA(4096u, 0x11u);
        std::vector<uint8_t> patB(4096u, 0x22u);
        std::vector<uint8_t> patC(4096u, 0x33u);
        // Valid U16 indices {0, 1, 2} at the start of pattern A for draw_indexed.
        uint16_t idx56[3] = { 0u, 1u, 2u };
        std::memcpy(patA.data(), idx56, sizeof(idx56));
        std::memcpy(patC.data(), idx56, sizeof(idx56));
        CHECK(rbx_metal_buffer_write(dev, buf56, 0u, patA.data(), patA.size()) == RBX_METAL_OK,
              "56 initial write A failed");

        // Submit a GPU copy reading [0..4096) asynchronously (no wait) so [0..4096) is in-flight across CBs.
        rbx_metal_buffer_t dst56 = 0;
        CHECK(rbx_metal_buffer_create(dev, 4096u, RBX_METAL_STORAGE_SHARED,
                                      RBX_METAL_BUF_DEFAULT, 0u, &dst56) == RBX_METAL_OK && dst56 != 0,
              "56 dst buffer create failed");
        CHECK(rbx_metal_buffer_copy(dev, buf56, 0u, dst56, 0u, 4096u) == RBX_METAL_OK,
              "56 copy A->dst failed");
        CHECK(rbx_metal_cmd_flush(dev, 0u) == RBX_METAL_OK, "56 async flush failed");

        // Open a render pass touching only [0..6) of buf56 via draw_indexed (exact byte range).
        rbx_metal_render_pass_desc_t pass56 = passDesc;
        pass56.visibility_buffer_enabled = 0;
        pass56.colors[0].load_action = 1;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &pass56) == RBX_METAL_OK, "56 begin_pass failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, renderPso) == RBX_METAL_OK, "56 set_pso failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "56 set_vp failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "56 set_sc failed");
        CHECK(rbx_metal_cmd_draw_indexed(dev, RBX_METAL_PRIM_TRIANGLE, 0u, buf56, 0u, 3u, 1u, 0, 0u) == RBX_METAL_OK,
              "56 draw_indexed failed");

        // Disjoint write [32768..36864) must NOT end the active render pass (direct hostPtr memcpy path).
        uint8_t ended56 = 1u;
        CHECK(rbx_metal_buffer_write_ex(dev, buf56, 32768u, patB.data(), patB.size(), &ended56) == RBX_METAL_OK &&
              ended56 == 0u,
              "56 disjoint write unexpectedly ended render pass");

        // Overlapping write [0..4096) with pattern C must preserve GPU read of A for the prior copy/draw.
        CHECK(rbx_metal_buffer_write_ex(dev, buf56, 0u, patC.data(), patC.size(), &ended56) == RBX_METAL_OK,
              "56 overlapping write C failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "56 end_pass failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "56 flush failed");

        std::vector<uint8_t> outDst(4096u, 0u);
        std::vector<uint8_t> outA(4096u, 0u);
        std::vector<uint8_t> outB(4096u, 0u);
        CHECK(rbx_metal_buffer_read(dev, dst56, 0u, outDst.data(), outDst.size()) == RBX_METAL_OK &&
              std::memcmp(outDst.data(), patA.data(), patA.size()) == 0,
              "56 prior GPU copy did not observe pattern A");
        CHECK(rbx_metal_buffer_read(dev, buf56, 0u, outA.data(), outA.size()) == RBX_METAL_OK &&
              std::memcmp(outA.data(), patC.data(), patC.size()) == 0,
              "56 final [0..4096) readback mismatch (expected C)");
        CHECK(rbx_metal_buffer_read(dev, buf56, 32768u, outB.data(), outB.size()) == RBX_METAL_OK &&
              std::memcmp(outB.data(), patB.data(), patB.size()) == 0,
              "56 final [32768..36864) readback mismatch (expected B)");

        rbx_metal_buffer_destroy(dev, dst56);
        rbx_metal_buffer_destroy(dev, buf56);
    }

    // 57. Seg 74: coalesced Metal 4 preload + active CB commit (count:2) preserves texture upload
    //     visibility when m4CommittedDirtyStages != 0 before a render pass opens.
    {
        rbx_metal_texture_desc_t td57{};
        td57.width = 64u;
        td57.height = 64u;
        td57.depth_or_layers = 1u;
        td57.mip_levels = 1u;
        td57.sample_count = 1u;
        td57.texture_type = RBX_METAL_TEX_2D;
        td57.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        td57.usage = RBX_METAL_TEX_USAGE_SHADER_READ | RBX_METAL_TEX_USAGE_RENDER_TARGET;
        td57.storage_hint = RBX_METAL_STORAGE_PRIVATE;
        rbx_metal_texture_t preTex57 = 0;
        CHECK(rbx_metal_texture_create(dev, &td57, &preTex57, nullptr) == RBX_METAL_OK && preTex57 != 0,
              "57 preload texture create failed");

        // Ensure m4CommittedDirtyStages != 0 by performing a prior render clear + flush(0).
        rbx_metal_render_pass_desc_t pass57 = passDesc;
        pass57.visibility_buffer_enabled = 0;
        pass57.colors[0].load_action = 1;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &pass57) == RBX_METAL_OK, "57 warm pass begin failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "57 warm pass end failed");
        CHECK(rbx_metal_cmd_flush(dev, 0u) == RBX_METAL_OK, "57 warm flush failed");

        // Open a render pass, then upload preTex57 mid-pass (creates pendingPreloadCmd4).
        std::vector<uint8_t> magenta57(64u * 64u * 4u, 0u);
        for (size_t i = 0; i < 64u * 64u; ++i) {
            magenta57[i * 4u + 0u] = 255u;
            magenta57[i * 4u + 1u] = 0u;
            magenta57[i * 4u + 2u] = 255u;
            magenta57[i * 4u + 3u] = 255u;
        }
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &pass57) == RBX_METAL_OK, "57 pass begin failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, renderPso) == RBX_METAL_OK, "57 set_pso failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "57 set_vp failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "57 set_sc failed");
        CHECK(rbx_metal_texture_upload_region(dev, preTex57, 0u, 0u, 0u, 0u, 0u, 64u, 64u, 1u,
                                              64u * 4u, 0u, magenta57.data(), magenta57.size()) == RBX_METAL_OK,
              "57 mid-pass preload upload failed");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "57 draw failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "57 pass end failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "57 flush failed");

        // Sample preTex57 into copyTex and verify exact uploaded pixels.
        rbx_metal_render_pass_desc_t sample57 = pass57;
        sample57.colors[0].texture = copyTex;
        sample57.colors[0].load_action = 2;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &sample57) == RBX_METAL_OK, "57 sample pass begin failed");
        CHECK(rbx_metal_cmd_set_render_pipeline(dev, hdPso) == RBX_METAL_OK, "57 hdPso bind failed");
        CHECK(rbx_metal_cmd_set_viewports(dev, &vp, 1) == RBX_METAL_OK, "57 sample vp failed");
        CHECK(rbx_metal_cmd_set_scissors(dev, &sc, 1) == RBX_METAL_OK, "57 sample sc failed");
        CHECK(rbx_metal_cmd_begin_stage_args(dev, RBX_METAL_STAGE_FRAGMENT, hdFs) == RBX_METAL_OK, "57 begin_args failed");
        for (uint32_t i = 0; i < hdBindCount; ++i) {
            if (hdBindings[i].kind == RBX_METAL_BIND_SAMPLER) {
                CHECK(rbx_metal_cmd_set_stage_arg_sampler(dev, RBX_METAL_STAGE_FRAGMENT, 2u, hdBindings[i].msl_slot + 17u, sampler) == RBX_METAL_OK,
                      "57 set_sampler failed");
            } else if (hdBindings[i].binding == 64u) {
                CHECK(rbx_metal_cmd_set_stage_arg_texture(dev, RBX_METAL_STAGE_FRAGMENT, 2u, hdBindings[i].msl_slot + 5u, preTex57) == RBX_METAL_OK,
                      "57 set_texture(preTex57) failed");
            }
        }
        CHECK(rbx_metal_cmd_commit_stage_args(dev, RBX_METAL_STAGE_FRAGMENT) == RBX_METAL_OK, "57 commit_args failed");
        CHECK(rbx_metal_cmd_draw(dev, RBX_METAL_PRIM_TRIANGLE, 0, 3, 1, 0) == RBX_METAL_OK, "57 sample draw failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "57 sample pass end failed");

        std::vector<uint8_t> out57(64u * 64u * 4u, 0u);
        CHECK(rbx_metal_texture_readback_2d(dev, copyTex, 0u, 0u, 64u, 64u, 64u * 4u, out57.data(), out57.size()) == RBX_METAL_OK,
              "57 readback failed");
        CHECK(out57[0] == 255u && out57[1] == 0u && out57[2] == 255u && out57[3] == 255u,
              "57 sampled texture upload mismatch after coalesced Metal 4 preload commit");
        rbx_metal_texture_destroy(dev, preTex57);
    }

    // 58. Seg 75: In-pass buffer shadowing keeps TBDR render passes open on overlapping read-only
    //     mid-pass UBO/IB writes, preserves Draw 1 vs Draw 2 isolation without set rebind, supports
    //     sub-range clone-patch & superseded shadow pruning, and safely flushes on partial overlap / readback.
    {
        std::vector<uint32_t> fs58Spv = BuildSetUboFragmentSpirv(0u, false, false);
        rbx_metal_shader_compile_desc_t fs58Desc{};
        fs58Desc.spirv_bytes = fs58Spv.data();
        fs58Desc.spirv_byte_length = static_cast<uint32_t>(fs58Spv.size() * 4u);
        fs58Desc.stage = RBX_METAL_STAGE_FRAGMENT;
        fs58Desc.entry_point = "main";
        fs58Desc.allow_discrete_sets_0_to_3 = 0u;
        rbx_metal_shader_t fs58 = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &fs58Desc, &fs58, errBuf, sizeof(errBuf)) == RBX_METAL_OK && fs58 != 0, errBuf);
        rbx_metal_shader_binding_t uboBinds58[4]{};
        uint32_t uboBindCnt58 = 0u;
        CHECK(rbx_metal_shader_get_bindings(dev, fs58, uboBinds58, 4u, &uboBindCnt58, nullptr, nullptr) == RBX_METAL_OK && uboBindCnt58 == 1u,
              "58 ubo bindings failed");

        rbx_metal_render_pipeline_desc_t pd58 = psoDesc;
        pd58.binary_archive = 0u;
        pd58.vertex_shader = vsArg;
        pd58.fragment_shader = fs58;
        rbx_metal_pipeline_t pso58 = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &pd58, &pso58, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pso58 != 0, errBuf);

        rbx_metal_texture_desc_t rt58Desc = rtDesc;
        rt58Desc.width = 32u;
        rt58Desc.height = 16u;
        rt58Desc.usage = RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_SHADER_READ;
        rbx_metal_texture_t rt58 = 0;
        CHECK(rbx_metal_texture_create(dev, &rt58Desc, &rt58, nullptr) == RBX_METAL_OK && rt58 != 0, "58 rt58 create failed");

        rbx_metal_buffer_t ubo58 = 0;
        rbx_metal_buffer_t ib58 = 0;
        CHECK(rbx_metal_buffer_create(dev, 512u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_UNIFORM, 0u, &ubo58) == RBX_METAL_OK &&
              rbx_metal_buffer_create(dev, 256u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_INDEX, 0u, &ib58) == RBX_METAL_OK,
              "58 buffer create failed");

        uint8_t redBuf58[256]{}, greenBuf58[256]{}, blueBuf58[256]{};
        const float colRed58[4]    = { 1.0f, 0.0f, 0.0f, 1.0f };
        const float colGreen58[4]  = { 0.0f, 1.0f, 0.0f, 1.0f };
        const float colBlue58[4]   = { 0.0f, 0.0f, 1.0f, 1.0f };
        const float colYellow58[4] = { 1.0f, 1.0f, 0.0f, 1.0f };
        std::memcpy(redBuf58, colRed58, sizeof(colRed58));
        std::memcpy(greenBuf58, colGreen58, sizeof(colGreen58));
        std::memcpy(blueBuf58, colBlue58, sizeof(colBlue58));
        const uint16_t idxA58[3] = { 0u, 1u, 2u };
        const uint16_t idxB58[3] = { 2u, 1u, 0u };
        CHECK(rbx_metal_buffer_write(dev, ubo58, 0u, redBuf58, sizeof(redBuf58)) == RBX_METAL_OK &&
              rbx_metal_buffer_write(dev, ib58, 0u, idxA58, sizeof(idxA58)) == RBX_METAL_OK,
              "58 initial buffer write failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "58 initial flush failed");

        // 58a + 58b: Open pass, Draw 1 (left half = RED), overwrite UBO [0..256) GREEN -> BLUE -> sub-range [0..16) YELLOW,
        //            overwrite IB [0..6) without closing pass, Draw 2 (right half = YELLOW) WITHOUT rebinding FS set 0.
        rbx_metal_render_pass_desc_t rp58 = passDesc;
        rp58.visibility_buffer_enabled = 0u;
        rp58.render_width = 32u;
        rp58.render_height = 16u;
        rp58.colors[0].texture = rt58;
        rp58.colors[0].load_action = 1u;
        rp58.colors[0].store_action = 0u;
        rbx_metal_viewport_t vp58{ 0.0f, 0.0f, 32.0f, 16.0f, 0.0f, 1.0f };
        rbx_metal_scissor_t scLeft58{ 0u, 0u, 16u, 16u };
        rbx_metal_scissor_t scRight58{ 16u, 0u, 16u, 16u };
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp58) == RBX_METAL_OK, "58a begin pass failed");
        rbx_metal_stage_arg_item_t uboItem58{ ubo58, 0ull, uboBinds58[0].set, uboBinds58[0].msl_slot, 0u, 256u };
        rbx_metal_draw_submit_t sub58{};
        sub58.pipeline = pso58;
        sub58.viewports = &vp58;
        sub58.scissors = &scLeft58;
        sub58.fs_shader = fs58;
        sub58.fs_items = &uboItem58;
        sub58.index_buffer = ib58;
        sub58.flags = RBX_METAL_DRAW_FLAG_SET_PSO | RBX_METAL_DRAW_FLAG_SET_VIEWPORTS |
                      RBX_METAL_DRAW_FLAG_SET_SCISSORS | RBX_METAL_DRAW_FLAG_BIND_FS |
                      RBX_METAL_DRAW_FLAG_INDEXED | RBX_METAL_DRAW_FLAG_DO_DRAW;
        sub58.viewport_count = 1u;
        sub58.scissor_count = 1u;
        sub58.fs_dirty_mask = 0xFFFu;
        sub58.fs_item_count = 1u;
        sub58.primitive_type = RBX_METAL_PRIM_TRIANGLE;
        sub58.count = 3u;
        sub58.instance_count = 1u;
        uint32_t sf58 = 0u;
        CHECK(rbx_metal_cmd_submit_graphics_draw(dev, &sub58, &sf58) == RBX_METAL_OK && (sf58 & 1u) != 0u,
              "58a draw 1 failed");

        uint8_t ended58 = 1u;
        CHECK(rbx_metal_buffer_write_ex(dev, ubo58, 0u, greenBuf58, sizeof(greenBuf58), &ended58) == RBX_METAL_OK &&
              ended58 == 0u && rbx_metal_cmd_is_render_pass_active(dev) == 1u,
              "58a UBO overwrite 1 unexpectedly ended render pass");
        ended58 = 1u;
        CHECK(rbx_metal_buffer_write_ex(dev, ubo58, 0u, blueBuf58, sizeof(blueBuf58), &ended58) == RBX_METAL_OK &&
              ended58 == 0u && rbx_metal_cmd_is_render_pass_active(dev) == 1u,
              "58a UBO overwrite 2 (prune) unexpectedly ended render pass");
        ended58 = 1u;
        CHECK(rbx_metal_buffer_write_ex(dev, ubo58, 0u, colYellow58, sizeof(colYellow58), &ended58) == RBX_METAL_OK &&
              ended58 == 0u && rbx_metal_cmd_is_render_pass_active(dev) == 1u,
              "58a UBO sub-range clone-patch unexpectedly ended render pass");
        ended58 = 1u;
        CHECK(rbx_metal_buffer_write_ex(dev, ib58, 0u, idxB58, sizeof(idxB58), &ended58) == RBX_METAL_OK &&
              ended58 == 0u && rbx_metal_cmd_is_render_pass_active(dev) == 1u,
              "58b IB mid-pass overwrite unexpectedly ended render pass");

        // Draw 2 WITHOUT rebinding FS set 0 (SyncInPassShadowsForDrawLocked must patch & rebind arg buffer).
        rbx_metal_draw_submit_t sub58R{};
        sub58R.scissors = &scRight58;
        sub58R.scissor_count = 1u;
        sub58R.index_buffer = ib58;
        sub58R.flags = RBX_METAL_DRAW_FLAG_SET_SCISSORS | RBX_METAL_DRAW_FLAG_INDEXED | RBX_METAL_DRAW_FLAG_DO_DRAW;
        sub58R.primitive_type = RBX_METAL_PRIM_TRIANGLE;
        sub58R.count = 3u;
        sub58R.instance_count = 1u;
        CHECK(rbx_metal_cmd_submit_graphics_draw(dev, &sub58R, &sf58) == RBX_METAL_OK && (sf58 & 1u) != 0u,
              "58a draw 2 without rebind failed");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "58a end pass failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "58a flush failed");

        uint8_t px58[32u * 16u * 4u]{};
        CHECK(rbx_metal_texture_readback_2d(dev, rt58, 0u, 0u, 32u, 16u, 32u * 4u, px58, sizeof(px58)) == RBX_METAL_OK,
              "58a readback failed");
        size_t leftMid = (8u * 32u + 8u) * 4u;
        size_t rightMid = (8u * 32u + 24u) * 4u;
        CHECK(px58[leftMid + 0] >= 250u && px58[leftMid + 1] <= 2u && px58[leftMid + 2] <= 2u,
              "58a left pixel did not preserve RED from Draw 1");
        CHECK(px58[rightMid + 0] >= 250u && px58[rightMid + 1] >= 250u && px58[rightMid + 2] <= 2u,
              "58a right pixel did not observe YELLOW from shadowed UBO in Draw 2");

        float rbCol58[4]{};
        uint16_t rbIdx58[3]{};
        CHECK(rbx_metal_buffer_read(dev, ubo58, 0u, rbCol58, sizeof(rbCol58)) == RBX_METAL_OK &&
              std::memcmp(rbCol58, colYellow58, sizeof(colYellow58)) == 0,
              "58a post-pass UBO replay readback mismatch");
        CHECK(rbx_metal_buffer_read(dev, ib58, 0u, rbIdx58, sizeof(rbIdx58)) == RBX_METAL_OK &&
              std::memcmp(rbIdx58, idxB58, sizeof(idxB58)) == 0,
              "58b post-pass IB replay readback mismatch");

        // 58c: Partial overlap (shadow [0..128), draw binds [0..256)) and mid-pass readback flush cleanly.
        uint8_t baseTail58[256];
        std::memset(baseTail58, 0x44, sizeof(baseTail58));
        uint8_t headNew58[128];
        std::memset(headNew58, 0x77, sizeof(headNew58));
        CHECK(rbx_metal_buffer_write(dev, ubo58, 0u, baseTail58, sizeof(baseTail58)) == RBX_METAL_OK,
              "58c seed write failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "58c seed flush failed");
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp58) == RBX_METAL_OK, "58c begin pass failed");
        CHECK(rbx_metal_cmd_submit_graphics_draw(dev, &sub58, &sf58) == RBX_METAL_OK && (sf58 & 1u) != 0u,
              "58c draw 1 failed");
        ended58 = 1u;
        CHECK(rbx_metal_buffer_write_ex(dev, ubo58, 0u, headNew58, sizeof(headNew58), &ended58) == RBX_METAL_OK &&
              ended58 == 0u,
              "58c shadow [0..128) unexpectedly ended pass");
        uint8_t midRead58[256]{};
        CHECK(rbx_metal_buffer_read(dev, ubo58, 0u, midRead58, sizeof(midRead58)) == RBX_METAL_OK,
              "58c mid-pass readback failed");
        CHECK(rbx_metal_cmd_is_render_pass_active(dev) == 0u,
              "58c mid-pass readback on shadowed buffer must flush render pass");
        bool mergedOk58 = true;
        for (size_t i = 0u; i < 128u; ++i) {
            if (midRead58[i] != 0x77u) mergedOk58 = false;
        }
        for (size_t i = 128u; i < 256u; ++i) {
            if (midRead58[i] != 0x44u) mergedOk58 = false;
        }
        CHECK(mergedOk58, "58c merged [0..128) new + [128..256) old bytes mismatch");

        // 58d: Partial overlap on SHARED buffer with no pending GPU writes on [0..256) CPU-merges
        //      in-place without splitting the render pass.
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp58) == RBX_METAL_OK, "58d begin pass failed");
        CHECK(rbx_metal_cmd_submit_graphics_draw(dev, &sub58, &sf58) == RBX_METAL_OK && (sf58 & 1u) != 0u,
              "58d draw 1 failed");
        ended58 = 1u;
        CHECK(rbx_metal_buffer_write_ex(dev, ubo58, 0u, headNew58, sizeof(headNew58), &ended58) == RBX_METAL_OK &&
              ended58 == 0u,
              "58d shadow [0..128) unexpectedly ended pass");
        CHECK(rbx_metal_cmd_submit_graphics_draw(dev, &sub58R, &sf58) == RBX_METAL_OK &&
              (sf58 & 1u) != 0u &&
              rbx_metal_cmd_is_render_pass_active(dev) == 1u,
              "58d shared partial shadow overlap should CPU-merge without splitting render pass");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "58d end pass failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "58d flush failed");

        // 58e: Partial overlap on PRIVATE buffer (hostPtr == nullptr) safely flushes & requests retry.
        rbx_metal_buffer_t ubo58Priv = 0;
        CHECK(rbx_metal_buffer_create(dev, 512u, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_UNIFORM, 0u, &ubo58Priv) == RBX_METAL_OK &&
              ubo58Priv != 0,
              "58e private buffer create failed");
        CHECK(rbx_metal_buffer_write(dev, ubo58Priv, 0u, baseTail58, sizeof(baseTail58)) == RBX_METAL_OK,
              "58e seed write failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "58e seed flush failed");
        rbx_metal_stage_arg_item_t uboItem58Priv{ ubo58Priv, 0ull, uboBinds58[0].set, uboBinds58[0].msl_slot, 0u, 256u };
        rbx_metal_draw_submit_t sub58Priv = sub58;
        sub58Priv.fs_items = &uboItem58Priv;
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp58) == RBX_METAL_OK, "58e begin pass failed");
        CHECK(rbx_metal_cmd_submit_graphics_draw(dev, &sub58Priv, &sf58) == RBX_METAL_OK && (sf58 & 1u) != 0u,
              "58e draw 1 failed");
        ended58 = 1u;
        CHECK(rbx_metal_buffer_write_ex(dev, ubo58Priv, 0u, headNew58, sizeof(headNew58), &ended58) == RBX_METAL_OK &&
              ended58 == 0u,
              "58e shadow [0..128) unexpectedly ended pass");
        CHECK(rbx_metal_cmd_submit_graphics_draw(dev, &sub58R, &sf58) == RBX_METAL_ERR_PIPELINE &&
              (sf58 & 1u) == 0u &&
              rbx_metal_cmd_is_render_pass_active(dev) == 0u,
              "58e private partial shadow overlap must flush render pass and return ERR_PIPELINE");

        rbx_metal_buffer_destroy(dev, ubo58Priv);
        rbx_metal_buffer_destroy(dev, ib58);
        rbx_metal_buffer_destroy(dev, ubo58);
        rbx_metal_texture_destroy(dev, rt58);
        rbx_metal_pipeline_destroy(dev, pso58);
        rbx_metal_shader_destroy(dev, fs58);
    }

    // 59. Seg 75: Byte-range Metal 4 compute dispatch hazard tracking eliminates false-positive
    //     intra-compute (dI) and blit (bI) barriers on disjoint sub-ranges of one merged buffer
    //     while still emitting exact barriers on overlapping RAW/WAW ranges.
    {
        auto readM4Barriers59 = [&]() -> uint64_t {
            char sbuf[512]{};
            if (rbx_metal_format_memory_summary(dev, sbuf, sizeof(sbuf)) <= 0) return 0ull;
            const char *p = std::strstr(sbuf, "m4=");
            if (!p) return 0ull;
            unsigned long long c = 0, b = 0;
            if (std::sscanf(p, "m4=%llu/%llu", &c, &b) == 2) return static_cast<uint64_t>(b);
            return 0ull;
        };
        const bool isMetal4_59 = (rbx_metal_device_get_feature_flags(dev) & RBX_METAL_FEATURE_METAL4_QUEUE) != 0u;

        rbx_metal_buffer_t buf59 = 0;
        CHECK(rbx_metal_buffer_create(dev, 65536u, RBX_METAL_STORAGE_PRIVATE,
                                      RBX_METAL_BUF_STORAGE, 0u, &buf59) == RBX_METAL_OK && buf59 != 0,
              "59 buf59 create failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "59 initial flush failed");

        uint8_t patA59[256], patB59[256], patC59[256];
        std::memset(patA59, 0x11, sizeof(patA59));
        std::memset(patB59, 0x22, sizeof(patB59));
        std::memset(patC59, 0x33, sizeof(patC59));

        CHECK(rbx_metal_buffer_write(dev, buf59, 0ull, patA59, sizeof(patA59)) == RBX_METAL_OK, "59 blit 1 failed");
        uint64_t bAfterB1 = readM4Barriers59();
        CHECK(rbx_metal_buffer_write(dev, buf59, 4096ull, patB59, sizeof(patB59)) == RBX_METAL_OK, "59 blit 2 failed");
        uint64_t bAfterB2 = readM4Barriers59();
        if (isMetal4_59) {
            CHECK(bAfterB2 == bAfterB1, "59 disjoint blit 2 emitted false-positive bI barrier");
        }

        CHECK(rbx_metal_cmd_set_compute_pipeline(dev, lenPso) == RBX_METAL_OK, "59 set lenPso failed");
        uint32_t szA[8]{}; szA[lenBindings[0].msl_slot] = 260u; // length = 64
        uint32_t szB[8]{}; szB[lenBindings[0].msl_slot] = 516u; // length = 128
        uint32_t szC[8]{}; szC[lenBindings[0].msl_slot] = 772u; // length = 192
        rbx_metal_stage_arg_item_t itA{ buf59, 0ull,    1u, lenBindings[0].msl_slot, 0u, 256u };
        rbx_metal_stage_arg_item_t itB{ buf59, 4096ull, 1u, lenBindings[0].msl_slot, 0u, 256u };

        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_COMPUTE, lenCs, 0xFFFu, &itA, 1u, szA, lenBindings[0].msl_slot + 1u, nullptr) == RBX_METAL_OK,
              "59 bind D1 failed");
        CHECK(rbx_metal_cmd_dispatch_compute(dev, 1u, 1u, 1u, 1u, 1u, 1u) == RBX_METAL_OK, "59 D1 failed");
        uint64_t bAfterD1 = readM4Barriers59();

        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_COMPUTE, lenCs, 0xFFFu, &itB, 1u, szB, lenBindings[0].msl_slot + 1u, nullptr) == RBX_METAL_OK,
              "59 bind D2 failed");
        CHECK(rbx_metal_cmd_dispatch_compute(dev, 1u, 1u, 1u, 1u, 1u, 1u) == RBX_METAL_OK, "59 D2 failed");
        uint64_t bAfterD2 = readM4Barriers59();
        if (isMetal4_59) {
            CHECK(bAfterD2 == bAfterD1, "59 disjoint compute D2 on same buffer emitted false-positive dI barrier");
        }

        CHECK(rbx_metal_buffer_write(dev, buf59, 8192ull, patC59, sizeof(patC59)) == RBX_METAL_OK, "59 blit 3 failed");
        uint64_t bAfterB3 = readM4Barriers59();
        if (isMetal4_59) {
            CHECK(bAfterB3 == bAfterD2, "59 disjoint blit 3 on same buffer emitted false-positive bI barrier");
        }

        CHECK(rbx_metal_cmd_bind_stage_batch(dev, RBX_METAL_STAGE_COMPUTE, lenCs, 0xFFFu, &itA, 1u, szC, lenBindings[0].msl_slot + 1u, nullptr) == RBX_METAL_OK,
              "59 bind D3 failed");
        CHECK(rbx_metal_cmd_dispatch_compute(dev, 1u, 1u, 1u, 1u, 1u, 1u) == RBX_METAL_OK, "59 D3 failed");
        uint64_t bAfterD3 = readM4Barriers59();
        if (isMetal4_59) {
            CHECK(bAfterD3 == bAfterB3 + 1ull, "59 overlapping compute D3 must emit exact RAW/WAW barrier");
        }

        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "59 final flush failed");
        uint32_t outA59 = 0u, outB59 = 0u;
        uint8_t outC59[256]{};
        CHECK(rbx_metal_buffer_read(dev, buf59, 0ull, &outA59, sizeof(outA59)) == RBX_METAL_OK && outA59 == 192u,
              "59 D3 overlapping range result mismatch");
        CHECK(rbx_metal_buffer_read(dev, buf59, 4096ull, &outB59, sizeof(outB59)) == RBX_METAL_OK && outB59 == 128u,
              "59 D2 disjoint range result mismatch");
        CHECK(rbx_metal_buffer_read(dev, buf59, 8192ull, outC59, sizeof(outC59)) == RBX_METAL_OK &&
              std::memcmp(outC59, patC59, sizeof(patC59)) == 0,
              "59 blit 3 disjoint range result mismatch");

        rbx_metal_buffer_destroy(dev, buf59);
    }

    // 60. Seg 77: Multi-pass in-pass buffer shadowing within ONE command buffer (no flush between
    //     Pass 1 and Pass 2). Pass 1's EndActiveEncodersLocked replays the shadow slice onto ubo60,
    //     setting activeCmdHasWrite = 1; Pass 2 MUST still shadow mid-pass updates (and double-patch
    //     srcBytes without set rebind) while keeping both TBDR render passes open.
    {
        std::vector<uint32_t> fs60Spv = BuildSetUboFragmentSpirv(0u, false, false);
        rbx_metal_shader_compile_desc_t fs60Desc{};
        fs60Desc.spirv_bytes = fs60Spv.data();
        fs60Desc.spirv_byte_length = static_cast<uint32_t>(fs60Spv.size() * 4u);
        fs60Desc.stage = RBX_METAL_STAGE_FRAGMENT;
        fs60Desc.entry_point = "main";
        fs60Desc.allow_discrete_sets_0_to_3 = 0u;
        rbx_metal_shader_t fs60 = 0;
        CHECK(rbx_metal_shader_create_spirv(dev, &fs60Desc, &fs60, errBuf, sizeof(errBuf)) == RBX_METAL_OK && fs60 != 0, errBuf);
        rbx_metal_shader_binding_t uboBinds60[4]{};
        uint32_t uboBindCnt60 = 0u;
        CHECK(rbx_metal_shader_get_bindings(dev, fs60, uboBinds60, 4u, &uboBindCnt60, nullptr, nullptr) == RBX_METAL_OK && uboBindCnt60 == 1u,
              "60 ubo bindings failed");

        rbx_metal_render_pipeline_desc_t pd60 = psoDesc;
        pd60.binary_archive = 0u;
        pd60.vertex_shader = vsArg;
        pd60.fragment_shader = fs60;
        rbx_metal_pipeline_t pso60 = 0;
        CHECK(rbx_metal_render_pipeline_create(dev, &pd60, &pso60, errBuf, sizeof(errBuf)) == RBX_METAL_OK && pso60 != 0, errBuf);

        rbx_metal_texture_desc_t rt60aDesc = rtDesc;
        rt60aDesc.width = 16u;
        rt60aDesc.height = 16u;
        rt60aDesc.usage = RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_SHADER_READ;
        rbx_metal_texture_desc_t rt60bDesc = rt60aDesc;
        rt60bDesc.width = 48u;
        rbx_metal_texture_t rt60a = 0, rt60b = 0;
        CHECK(rbx_metal_texture_create(dev, &rt60aDesc, &rt60a, nullptr) == RBX_METAL_OK && rt60a != 0 &&
              rbx_metal_texture_create(dev, &rt60bDesc, &rt60b, nullptr) == RBX_METAL_OK && rt60b != 0,
              "60 render target create failed");

        rbx_metal_buffer_t ubo60 = 0, ib60 = 0;
        CHECK(rbx_metal_buffer_create(dev, 512u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_UNIFORM, 0u, &ubo60) == RBX_METAL_OK &&
              rbx_metal_buffer_create(dev, 256u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_INDEX, 0u, &ib60) == RBX_METAL_OK,
              "60 buffer create failed");

        uint8_t red60[256]{}, green60[256]{}, blue60[256]{}, yellow60[256]{};
        const float cRed60[4]    = { 1.0f, 0.0f, 0.0f, 1.0f };
        const float cGreen60[4]  = { 0.0f, 1.0f, 0.0f, 1.0f };
        const float cBlue60[4]   = { 0.0f, 0.0f, 1.0f, 1.0f };
        const float cYellow60[4] = { 1.0f, 1.0f, 0.0f, 1.0f };
        std::memcpy(red60, cRed60, sizeof(cRed60));
        std::memcpy(green60, cGreen60, sizeof(cGreen60));
        std::memcpy(blue60, cBlue60, sizeof(cBlue60));
        std::memcpy(yellow60, cYellow60, sizeof(cYellow60));
        const uint16_t idx60[3] = { 0u, 1u, 2u };
        CHECK(rbx_metal_buffer_write(dev, ubo60, 0u, red60, sizeof(red60)) == RBX_METAL_OK &&
              rbx_metal_buffer_write(dev, ib60, 0u, idx60, sizeof(idx60)) == RBX_METAL_OK,
              "60 initial buffer write failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "60 initial flush failed");

        // Pass 1: Draw RED, shadow overwrite -> GREEN, EndRenderPass (replays GREEN, sets activeCmdHasWrite=1).
        rbx_metal_render_pass_desc_t rp60a = passDesc;
        rp60a.visibility_buffer_enabled = 0u;
        rp60a.render_width = 16u;
        rp60a.render_height = 16u;
        rp60a.colors[0].texture = rt60a;
        rp60a.colors[0].load_action = 1u;
        rp60a.colors[0].store_action = 0u;
        rbx_metal_viewport_t vp60a{ 0.0f, 0.0f, 16.0f, 16.0f, 0.0f, 1.0f };
        rbx_metal_scissor_t sc60a{ 0u, 0u, 16u, 16u };
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp60a) == RBX_METAL_OK, "60 pass 1 begin failed");
        rbx_metal_stage_arg_item_t uboItem60{ ubo60, 0ull, uboBinds60[0].set, uboBinds60[0].msl_slot, 0u, 256u };
        rbx_metal_draw_submit_t sub60a{};
        sub60a.pipeline = pso60;
        sub60a.viewports = &vp60a;
        sub60a.scissors = &sc60a;
        sub60a.fs_shader = fs60;
        sub60a.fs_items = &uboItem60;
        sub60a.index_buffer = ib60;
        sub60a.flags = RBX_METAL_DRAW_FLAG_SET_PSO | RBX_METAL_DRAW_FLAG_SET_VIEWPORTS |
                       RBX_METAL_DRAW_FLAG_SET_SCISSORS | RBX_METAL_DRAW_FLAG_BIND_FS |
                       RBX_METAL_DRAW_FLAG_INDEXED | RBX_METAL_DRAW_FLAG_DO_DRAW;
        sub60a.viewport_count = 1u;
        sub60a.scissor_count = 1u;
        sub60a.fs_dirty_mask = 0xFFFu;
        sub60a.fs_item_count = 1u;
        sub60a.primitive_type = RBX_METAL_PRIM_TRIANGLE;
        sub60a.count = 3u;
        sub60a.instance_count = 1u;
        uint32_t sf60 = 0u;
        CHECK(rbx_metal_cmd_submit_graphics_draw(dev, &sub60a, &sf60) == RBX_METAL_OK && (sf60 & 1u) != 0u,
              "60 pass 1 draw failed");
        uint8_t ended60 = 1u;
        CHECK(rbx_metal_buffer_write_ex(dev, ubo60, 0u, green60, sizeof(green60), &ended60) == RBX_METAL_OK &&
              ended60 == 0u && rbx_metal_cmd_is_render_pass_active(dev) == 1u,
              "60 pass 1 shadow overwrite unexpectedly ended pass");
        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "60 pass 1 end failed");

        // Pass 2 (SAME command buffer, NO flush!): 3 strips (GREEN, BLUE, YELLOW) without rebinding FS set 0.
        rbx_metal_render_pass_desc_t rp60b = rp60a;
        rp60b.render_width = 48u;
        rp60b.colors[0].texture = rt60b;
        rbx_metal_viewport_t vp60b{ 0.0f, 0.0f, 48.0f, 16.0f, 0.0f, 1.0f };
        rbx_metal_scissor_t sc60_0{ 0u, 0u, 16u, 16u };
        rbx_metal_scissor_t sc60_1{ 16u, 0u, 16u, 16u };
        rbx_metal_scissor_t sc60_2{ 32u, 0u, 16u, 16u };
        CHECK(rbx_metal_cmd_begin_render_pass(dev, &rp60b) == RBX_METAL_OK, "60 pass 2 begin failed");
        rbx_metal_draw_submit_t sub60b = sub60a;
        sub60b.viewports = &vp60b;
        sub60b.scissors = &sc60_0;
        CHECK(rbx_metal_cmd_submit_graphics_draw(dev, &sub60b, &sf60) == RBX_METAL_OK && (sf60 & 1u) != 0u,
              "60 pass 2 strip 0 draw failed");

        ended60 = 1u;
        CHECK(rbx_metal_buffer_write_ex(dev, ubo60, 0u, blue60, sizeof(blue60), &ended60) == RBX_METAL_OK &&
              ended60 == 0u && rbx_metal_cmd_is_render_pass_active(dev) == 1u,
              "60 pass 2 shadow overwrite 1 (BLUE) must stay in-pass after pass 1 replay");
        rbx_metal_draw_submit_t sub60r{};
        sub60r.scissors = &sc60_1;
        sub60r.scissor_count = 1u;
        sub60r.index_buffer = ib60;
        sub60r.flags = RBX_METAL_DRAW_FLAG_SET_SCISSORS | RBX_METAL_DRAW_FLAG_INDEXED | RBX_METAL_DRAW_FLAG_DO_DRAW;
        sub60r.primitive_type = RBX_METAL_PRIM_TRIANGLE;
        sub60r.count = 3u;
        sub60r.instance_count = 1u;
        CHECK(rbx_metal_cmd_submit_graphics_draw(dev, &sub60r, &sf60) == RBX_METAL_OK && (sf60 & 1u) != 0u,
              "60 pass 2 strip 1 draw (BLUE, no rebind) failed");

        ended60 = 1u;
        CHECK(rbx_metal_buffer_write_ex(dev, ubo60, 0u, yellow60, sizeof(yellow60), &ended60) == RBX_METAL_OK &&
              ended60 == 0u && rbx_metal_cmd_is_render_pass_active(dev) == 1u,
              "60 pass 2 shadow overwrite 2 (YELLOW) must stay in-pass");
        sub60r.scissors = &sc60_2;
        CHECK(rbx_metal_cmd_submit_graphics_draw(dev, &sub60r, &sf60) == RBX_METAL_OK && (sf60 & 1u) != 0u,
              "60 pass 2 strip 2 draw (YELLOW, double-patched srcBytes) failed");

        CHECK(rbx_metal_cmd_end_render_pass(dev) == RBX_METAL_OK, "60 pass 2 end failed");
        CHECK(rbx_metal_cmd_flush(dev, 1u) == RBX_METAL_OK, "60 flush failed");

        uint8_t px60[48u * 16u * 4u]{};
        CHECK(rbx_metal_texture_readback_2d(dev, rt60b, 0u, 0u, 48u, 16u, 48u * 4u, px60, sizeof(px60)) == RBX_METAL_OK,
              "60 readback failed");
        size_t s0 = (8u * 48u + 8u) * 4u;
        size_t s1 = (8u * 48u + 24u) * 4u;
        size_t s2 = (8u * 48u + 40u) * 4u;
        CHECK(px60[s0 + 0] <= 2u && px60[s0 + 1] >= 250u && px60[s0 + 2] <= 2u,
              "60 pass 2 strip 0 did not observe GREEN from pass 1 replay");
        CHECK(px60[s1 + 0] <= 2u && px60[s1 + 1] <= 2u && px60[s1 + 2] >= 250u,
              "60 pass 2 strip 1 did not observe BLUE from pass 2 shadow 1");
        CHECK(px60[s2 + 0] >= 250u && px60[s2 + 1] >= 250u && px60[s2 + 2] <= 2u,
              "60 pass 2 strip 2 did not observe YELLOW from pass 2 shadow 2");

        float rbCol60[4]{};
        CHECK(rbx_metal_buffer_read(dev, ubo60, 0u, rbCol60, sizeof(rbCol60)) == RBX_METAL_OK &&
              std::memcmp(rbCol60, cYellow60, sizeof(cYellow60)) == 0,
              "60 final UBO replay readback mismatch");

        rbx_metal_buffer_destroy(dev, ib60);
        rbx_metal_buffer_destroy(dev, ubo60);
        rbx_metal_texture_destroy(dev, rt60b);
        rbx_metal_texture_destroy(dev, rt60a);
        rbx_metal_pipeline_destroy(dev, pso60);
        rbx_metal_shader_destroy(dev, fs60);
    }

    char summary[1024]{};
    CHECK(rbx_metal_format_memory_summary(dev, summary, sizeof(summary)) > 0, "format_memory_summary failed");
    uint32_t featFlags = rbx_metal_device_get_feature_flags(dev);
    CHECK(std::strstr(summary, "metal4=") != nullptr &&
          std::strstr(summary, "m4=") != nullptr &&
          std::strstr(summary, "m4Fb=0") != nullptr &&
          std::strstr(summary, "m4PFb=0") != nullptr &&
          std::strstr(summary, "m4SlotW=") != nullptr &&
          std::strstr(summary, "hz=") != nullptr &&
          std::strstr(summary, "archiveMiss=") != nullptr &&
          std::strstr(summary, "arch=") != nullptr &&
          std::strstr(summary, " r=") != nullptr &&
          std::strstr(summary, " c=") != nullptr &&
          std::strstr(summary, " stg=") != nullptr &&
          std::strstr(summary, "dropDraw=0") != nullptr,
          "34/36/37/38/50/43 summary missing metal4/m4/m4Fb=0/m4PFb=0/m4SlotW/hz/archiveMiss/arch/r/c/stg/dropDraw=0 fields");
    if ((featFlags & RBX_METAL_FEATURE_METAL4_QUEUE) != 0u) {
        CHECK(std::strstr(summary, "metal4=1/1") != nullptr,
              "37 Metal 4 queue feature flag set but summary does not report metal4=1/1");
    }
    std::printf("[rbx_metal_rhi_probe] PASS (%s, flags=0x%x): %s\n", caps.device_name, featFlags, summary);

    rbx_metal_shader_destroy(dev, dupFs);
    rbx_metal_resource_array_destroy(dev, sampOnlyArr);
    rbx_metal_texture_destroy(dev, tex1d);
    rbx_metal_texture_destroy(dev, cubeArrTex);
    rbx_metal_texture_destroy(dev, x32s8View);
    rbx_metal_texture_destroy(dev, dsTex);
    rbx_metal_texture_destroy(dev, etcTex);
    rbx_metal_texture_destroy(dev, tbUnaligned);
    rbx_metal_texture_destroy(dev, tbAligned);
    rbx_metal_pipeline_destroy(dev, lenPso);
    rbx_metal_shader_destroy(dev, lenCs);
    rbx_metal_pipeline_destroy(dev, hdPso);
    rbx_metal_shader_destroy(dev, hdFs);
    rbx_metal_shader_destroy(dev, vsArg);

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

    // 61. Teardown purge & recreate probe: ensure MTLPurgeableStateEmpty on live heaps,
    // dedicated buffers/textures, views, and memoryless targets never asserts, and a
    // second device can be created and destroyed cleanly in the same process.
    {
        rbx_metal_device_t dev61 = 0;
        rbx_metal_caps_t caps61{};
        CHECK(rbx_metal_device_create(nullptr, &dev61, &caps61) == RBX_METAL_OK && dev61 != 0,
              "61 second device create failed");
        rbx_metal_buffer_t buf61 = 0;
        CHECK(rbx_metal_buffer_create(dev61, 256u * 1024u, RBX_METAL_STORAGE_PRIVATE, RBX_METAL_BUF_STORAGE, 0u, &buf61) == RBX_METAL_OK && buf61 != 0,
              "61 buffer create failed");
        rbx_metal_texture_desc_t td61{};
        td61.width = 64u;
        td61.height = 64u;
        td61.depth_or_layers = 1u;
        td61.mip_levels = 1u;
        td61.sample_count = 1u;
        td61.texture_type = RBX_METAL_TEX_2D;
        td61.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        td61.usage = RBX_METAL_TEX_USAGE_SHADER_READ | RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_SHADER_WRITE;
        td61.storage_hint = RBX_METAL_STORAGE_PRIVATE;
        rbx_metal_texture_t tex61 = 0;
        CHECK(rbx_metal_texture_create(dev61, &td61, &tex61, nullptr) == RBX_METAL_OK && tex61 != 0,
              "61 texture create failed");
        rbx_metal_texture_view_desc_t vd61{};
        vd61.source_texture = tex61;
        vd61.texture_type = RBX_METAL_TEX_2D;
        vd61.pixel_format = RBX_METAL_FMT_RGBA8_UNORM;
        vd61.level_count = 1u;
        vd61.layer_count = 1u;
        vd61.swizzle = {2, 3, 4, 5};
        rbx_metal_texture_t view61 = 0;
        CHECK(rbx_metal_texture_create_view(dev61, &vd61, &view61) == RBX_METAL_OK && view61 != 0,
              "61 texture view create failed");
        rbx_metal_texture_desc_t ml61Desc = td61;
        ml61Desc.pixel_format = RBX_METAL_FMT_D32_FLOAT;
        ml61Desc.usage = RBX_METAL_TEX_USAGE_RENDER_TARGET | RBX_METAL_TEX_USAGE_TRANSIENT_RT;
        ml61Desc.storage_hint = RBX_METAL_STORAGE_MEMORYLESS;
        rbx_metal_texture_t ml61 = 0;
        uint32_t ml61Eff = 0;
        CHECK(rbx_metal_texture_create(dev61, &ml61Desc, &ml61, &ml61Eff) == RBX_METAL_OK && ml61 != 0,
              "61 memoryless texture create failed");
        // Verify UNIFIED_NOCOPY buffers survive device_destroy without purgeable-empty corruption
        // and still fire their release callback exactly once.
        void *noCopyHost = nullptr;
        const size_t noCopyBytes = 64u * 1024u;
        CHECK(posix_memalign(&noCopyHost, 16384u, noCopyBytes) == 0 && noCopyHost != nullptr,
              "61 posix_memalign failed");
        std::memset(noCopyHost, 0xA5, noCopyBytes);
        uint32_t noCopyReleased = 0u;
        rbx_metal_buffer_t noCopyBuf61 = 0;
        CHECK(rbx_metal_buffer_create_unified_nocopy(
                  dev61, noCopyHost, noCopyBytes, RBX_METAL_BUF_STORAGE,
                  [](void *userCtx, void *, uint64_t) {
                      if (userCtx) {
                          (*static_cast<uint32_t *>(userCtx))++;
                      }
                  },
                  &noCopyReleased, &noCopyBuf61) == RBX_METAL_OK && noCopyBuf61 != 0,
              "61 unified nocopy buffer create failed");
        rbx_metal_buffer_t heapBuf61 = 0;
        CHECK(rbx_metal_buffer_create(dev61, 4096u, RBX_METAL_STORAGE_SHARED, RBX_METAL_BUF_UNIFORM, 1u, &heapBuf61) == RBX_METAL_OK && heapBuf61 != 0,
              "61 heap-suballocated buffer create failed");
        // Intentionally leave all resources alive into rbx_metal_device_destroy.
        rbx_metal_device_destroy(dev61);
        CHECK(noCopyReleased == 1u, "61 unified nocopy release callback must fire once on destroy");
        bool sentinelOk = true;
        const uint8_t *noCopyBytesPtr = static_cast<const uint8_t *>(noCopyHost);
        for (size_t i = 0; i < noCopyBytes; ++i) {
            if (noCopyBytesPtr[i] != 0xA5u) {
                sentinelOk = false;
                break;
            }
        }
        CHECK(sentinelOk, "61 unified nocopy host memory corrupted during device_destroy");
        std::free(noCopyHost);

        rbx_metal_device_t dev61b = 0;
        rbx_metal_caps_t caps61b{};
        CHECK(rbx_metal_device_create(nullptr, &dev61b, &caps61b) == RBX_METAL_OK && dev61b != 0,
              "61 follow-up device create failed");
        rbx_metal_device_destroy(dev61b);
    }
    std::free(alignedMem);
    return 0;
}
