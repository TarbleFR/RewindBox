// rbstress_cover: adversarial workload for the passes that do not load what their first draw replaces
// (Azahar eighth series, "clear by draw", RenderManager::BeginRendering / PicaCore::ComputeDrawCover).
// Twelve 64x64 RGB565 + D24S8 render-to-texture targets, one per case. Each frame, every target gets a
// pass whose first draw is the case's quad, then probes whose result depends on what the pass kept
// from the previous frame where the quad did not write: a cube tested with GPU_GREATER against the old
// depth and a blended quad reading the old colour. The top screen shows the twelve textures, so any
// pixel a pass wrongly dropped changes the image the harness hashes (RBH_POISON=1 makes it certain).
// Positive cases (the load may go): 0 full quad at the far plane (z = 0: depth cleared to its value),
// 1 full quad inside the depth range (nothing loaded), 9 strip, 10 indexed. Negative cases (the load
// must stay): 2 partial quad, 3 back-facing quad culled, 4 alpha test, 5 inside-box scissor smaller
// than the target, 6 quad crossing the far plane (clipped), 7 stencil test, 8 viewport smaller than the
// target; 11 blended quad (depth may go, colour must stay); 12 stencil replaced everywhere (cleared to the
// reference); 13 stencil replaced through a partial write mask (loaded); 14 textured quad at the far
// plane (depth cleared, colour loaded: not a known flat colour; case 0's flat colour is cleared); 15 full
// quad inside the depth range tested GREATER and 16 flat quad at the far plane tested LEQUAL (the depth
// test can fail: nothing may be dropped).
// Animation depends only on the frame counter.
#include <3ds.h>
#include <citro3d.h>
#include <string.h>
#include "vshader_shbin.h"

// COVER_STENCIL_BAND=0 (rbstress_cover_vs): the probes never write the stencil, so the planes of the
// targets other than cases 12 and 13 stay virtual (E07) and their passes take that path.
#ifndef COVER_STENCIL_BAND
#define COVER_STENCIL_BAND 1
#endif

typedef struct {
    float pos[3];
    float tc[2];
    float nrm[3];
} vertex;

static const vertex verts[] = {
    // cube (0..35)
    {{-0.5f, -0.5f, +0.5f}, {0, 0}, {0, 0, +1}}, {{+0.5f, -0.5f, +0.5f}, {1, 0}, {0, 0, +1}},
    {{+0.5f, +0.5f, +0.5f}, {1, 1}, {0, 0, +1}}, {{+0.5f, +0.5f, +0.5f}, {1, 1}, {0, 0, +1}},
    {{-0.5f, +0.5f, +0.5f}, {0, 1}, {0, 0, +1}}, {{-0.5f, -0.5f, +0.5f}, {0, 0}, {0, 0, +1}},
    {{-0.5f, -0.5f, -0.5f}, {0, 0}, {0, 0, -1}}, {{-0.5f, +0.5f, -0.5f}, {1, 0}, {0, 0, -1}},
    {{+0.5f, +0.5f, -0.5f}, {1, 1}, {0, 0, -1}}, {{+0.5f, +0.5f, -0.5f}, {1, 1}, {0, 0, -1}},
    {{+0.5f, -0.5f, -0.5f}, {0, 1}, {0, 0, -1}}, {{-0.5f, -0.5f, -0.5f}, {0, 0}, {0, 0, -1}},
    {{+0.5f, -0.5f, -0.5f}, {0, 0}, {+1, 0, 0}}, {{+0.5f, +0.5f, -0.5f}, {1, 0}, {+1, 0, 0}},
    {{+0.5f, +0.5f, +0.5f}, {1, 1}, {+1, 0, 0}}, {{+0.5f, +0.5f, +0.5f}, {1, 1}, {+1, 0, 0}},
    {{+0.5f, -0.5f, +0.5f}, {0, 1}, {+1, 0, 0}}, {{+0.5f, -0.5f, -0.5f}, {0, 0}, {+1, 0, 0}},
    {{-0.5f, -0.5f, -0.5f}, {0, 0}, {-1, 0, 0}}, {{-0.5f, -0.5f, +0.5f}, {1, 0}, {-1, 0, 0}},
    {{-0.5f, +0.5f, +0.5f}, {1, 1}, {-1, 0, 0}}, {{-0.5f, +0.5f, +0.5f}, {1, 1}, {-1, 0, 0}},
    {{-0.5f, +0.5f, -0.5f}, {0, 1}, {-1, 0, 0}}, {{-0.5f, -0.5f, -0.5f}, {0, 0}, {-1, 0, 0}},
    {{-0.5f, +0.5f, -0.5f}, {0, 0}, {0, +1, 0}}, {{-0.5f, +0.5f, +0.5f}, {1, 0}, {0, +1, 0}},
    {{+0.5f, +0.5f, +0.5f}, {1, 1}, {0, +1, 0}}, {{+0.5f, +0.5f, +0.5f}, {1, 1}, {0, +1, 0}},
    {{+0.5f, +0.5f, -0.5f}, {0, 1}, {0, +1, 0}}, {{-0.5f, +0.5f, -0.5f}, {0, 0}, {0, +1, 0}},
    {{-0.5f, -0.5f, -0.5f}, {0, 0}, {0, -1, 0}}, {{+0.5f, -0.5f, -0.5f}, {1, 0}, {0, -1, 0}},
    {{+0.5f, -0.5f, +0.5f}, {1, 1}, {0, -1, 0}}, {{+0.5f, -0.5f, +0.5f}, {1, 1}, {0, -1, 0}},
    {{-0.5f, -0.5f, +0.5f}, {0, 1}, {0, -1, 0}}, {{-0.5f, -0.5f, -0.5f}, {0, 0}, {0, -1, 0}},
    // quad list facing +Z, counter-clockwise (36..41)
    {{-1.0f, -1.0f, 0.0f}, {0, 0}, {0, 0, 1}}, {{+1.0f, -1.0f, 0.0f}, {1, 0}, {0, 0, 1}},
    {{+1.0f, +1.0f, 0.0f}, {1, 1}, {0, 0, 1}}, {{+1.0f, +1.0f, 0.0f}, {1, 1}, {0, 0, 1}},
    {{-1.0f, +1.0f, 0.0f}, {0, 1}, {0, 0, 1}}, {{-1.0f, -1.0f, 0.0f}, {0, 0}, {0, 0, 1}},
    // quad strip (42..45)
    {{-1.0f, -1.0f, 0.0f}, {0, 0}, {0, 0, 1}}, {{+1.0f, -1.0f, 0.0f}, {1, 0}, {0, 0, 1}},
    {{-1.0f, +1.0f, 0.0f}, {0, 1}, {0, 0, 1}}, {{+1.0f, +1.0f, 0.0f}, {1, 1}, {0, 0, 1}},
    // four corners for the indexed quad (46..49)
    {{-1.0f, -1.0f, 0.0f}, {0, 0}, {0, 0, 1}}, {{+1.0f, -1.0f, 0.0f}, {1, 0}, {0, 0, 1}},
    {{+1.0f, +1.0f, 0.0f}, {1, 1}, {0, 0, 1}}, {{-1.0f, +1.0f, 0.0f}, {0, 1}, {0, 0, 1}},
};
#define CUBE_FIRST 0
#define CUBE_COUNT 36
#define QUAD_FIRST 36
#define QUAD_COUNT 6
#define STRIP_FIRST 42
#define NUM_CASES 17

static DVLB_s* vshader_dvlb;
static shaderProgram_s program;
static int uLoc_projection, uLoc_modelView, uLoc_tint;
static C3D_Tex tex_leaves;
static C3D_Tex case_tex[NUM_CASES];
static C3D_RenderTarget* case_rt[NUM_CASES];
static void* vbo;
static u8* indices;

static u32 tiled_index(u32 x, u32 y, u32 w) {
    const u32 m = (x & 1) | ((y & 1) << 1) | ((x & 2) << 1) | ((y & 2) << 2) | ((x & 4) << 2) |
                  ((y & 4) << 3);
    return ((y >> 3) * (w >> 3) + (x >> 3)) * 64 + m;
}

static void env_flat(void) {
    C3D_TexEnv* env = C3D_GetTexEnv(0);
    C3D_TexEnvInit(env);
    C3D_TexEnvSrc(env, C3D_Both, GPU_PRIMARY_COLOR, 0, 0);
    C3D_TexEnvFunc(env, C3D_Both, GPU_REPLACE);
    C3D_TexEnvInit(C3D_GetTexEnv(1));
}

static void env_textured(void) {
    C3D_TexEnv* env = C3D_GetTexEnv(0);
    C3D_TexEnvInit(env);
    C3D_TexEnvSrc(env, C3D_Both, GPU_TEXTURE0, GPU_PRIMARY_COLOR, 0);
    C3D_TexEnvFunc(env, C3D_Both, GPU_MODULATE);
    C3D_TexEnvInit(C3D_GetTexEnv(1));
}

static void set_tint(float r, float g, float b, float a) {
    C3D_FVUnifSet(GPU_VERTEX_SHADER, uLoc_tint, r, g, b, a);
}

static void set_matrices(const C3D_Mtx* proj, const C3D_Mtx* mv) {
    C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_projection, proj);
    C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_modelView, mv);
}

static void default_state(void) {
    C3D_CullFace(GPU_CULL_BACK_CCW);
    C3D_DepthTest(true, GPU_ALWAYS, GPU_WRITE_ALL);
    C3D_AlphaTest(false, GPU_ALWAYS, 0);
    C3D_StencilTest(false, GPU_ALWAYS, 0, 0, 0);
    C3D_StencilOp(GPU_STENCIL_KEEP, GPU_STENCIL_KEEP, GPU_STENCIL_KEEP);
    C3D_AlphaBlend(GPU_BLEND_ADD, GPU_BLEND_ADD, GPU_ONE, GPU_ZERO, GPU_ONE, GPU_ZERO);
    C3D_SetScissor(GPU_SCISSOR_DISABLE, 0, 0, 0, 0);
    env_flat();
}

// The case's quad, first draw of the pass on its target.
static void draw_case(int c, u32 frame) {
    C3D_Mtx id, mv;
    Mtx_Identity(&id);
    Mtx_Identity(&mv);
    const float k = (float)((frame * 7 + c * 13) % 64) / 64.0f;
    set_tint(0.2f + 0.6f * k, 0.9f - 0.5f * k, 0.15f + 0.05f * c, 1.0f);
    switch (c) {
    case 0: // full, far plane
        break;
    case 1: // full, inside the depth range
    case 9:
    case 10:
    case 11:
        Mtx_Translate(&mv, 0.0f, 0.0f, -0.5f, true);
        break;
    case 2: // partial: 80 % of the viewport
        Mtx_Translate(&mv, 0.0f, 0.0f, -0.5f, true);
        Mtx_Scale(&mv, 0.8f, 0.8f, 1.0f);
        break;
    case 3: // back-facing (winding reversed), culled
        Mtx_Translate(&mv, 0.0f, 0.0f, -0.5f, true);
        Mtx_Scale(&mv, -1.0f, 1.0f, 1.0f);
        break;
    case 4: // alpha test with holes
        Mtx_Translate(&mv, 0.0f, 0.0f, -0.5f, true);
        env_textured();
        C3D_TexBind(0, &tex_leaves);
        C3D_AlphaTest(true, GPU_GREATER, 0x80);
        break;
    case 5: // scissor keeping the inside of a smaller box
        Mtx_Translate(&mv, 0.0f, 0.0f, -0.5f, true);
        C3D_SetScissor(GPU_SCISSOR_NORMAL, 8, 8, 56, 56);
        break;
    case 6: // crosses the far plane: the half with z > 0 is clipped
        Mtx_Translate(&mv, 0.0f, 0.0f, -0.2f, true);
        Mtx_RotateX(&mv, 0.6f, true);
        break;
    case 7: // stencil test that can fail
        Mtx_Translate(&mv, 0.0f, 0.0f, -0.5f, true);
        C3D_StencilTest(true, GPU_EQUAL, 1, 0xFF, 0x00);
        break;
    case 8: // viewport smaller than the target
        Mtx_Translate(&mv, 0.0f, 0.0f, -0.5f, true);
        C3D_SetViewport(0, 0, 32, 48);
        break;
    case 12: // stencil replaced everywhere with 2
        Mtx_Translate(&mv, 0.0f, 0.0f, -0.5f, true);
        C3D_StencilTest(true, GPU_ALWAYS, 2, 0xFF, 0xFF);
        C3D_StencilOp(GPU_STENCIL_KEEP, GPU_STENCIL_KEEP, GPU_STENCIL_REPLACE);
        break;
    case 15: // the depth test can fail: colour and depth must be loaded
        Mtx_Translate(&mv, 0.0f, 0.0f, -0.5f, true);
        C3D_DepthTest(true, GPU_GREATER, GPU_WRITE_ALL);
        break;
    case 16: // flat colour at the far plane, depth test that can fail
        C3D_DepthTest(true, GPU_LEQUAL, GPU_WRITE_ALL);
        break;
    case 14: // textured, at the far plane
        env_textured();
        C3D_TexBind(0, &tex_leaves);
        break;
    case 13: // stencil replaced through a partial write mask: the other bits stay
        Mtx_Translate(&mv, 0.0f, 0.0f, -0.5f, true);
        C3D_StencilTest(true, GPU_ALWAYS, 2, 0xFF, 0x0F);
        C3D_StencilOp(GPU_STENCIL_KEEP, GPU_STENCIL_KEEP, GPU_STENCIL_REPLACE);
        break;
    }
    if (c == 11) {
        set_tint(0.9f, 0.3f, 0.2f, 0.5f);
        C3D_AlphaBlend(GPU_BLEND_ADD, GPU_BLEND_ADD, GPU_SRC_ALPHA, GPU_ONE_MINUS_SRC_ALPHA, GPU_SRC_ALPHA,
                       GPU_ONE_MINUS_SRC_ALPHA);
    }
    set_matrices(&id, &mv);
    if (c == 9) {
        C3D_DrawArrays(GPU_TRIANGLE_STRIP, STRIP_FIRST, 4);
    } else if (c == 10) {
        C3D_DrawElements(GPU_TRIANGLES, 6, C3D_UNSIGNED_BYTE, indices);
    } else {
        C3D_DrawArrays(GPU_TRIANGLES, QUAD_FIRST, QUAD_COUNT);
    }
    if (c == 8) {
        C3D_SetViewport(0, 0, 64, 64);
    }
    default_state();
}

// Probes: their result depends on the depth and colour the pass kept where the quad did not write.
static void draw_probes(int c, u32 frame) {
    C3D_Mtx proj, mv;
    Mtx_PerspTilt(&proj, C3D_AngleFromDegrees(60.0f), 1.0f, 0.1f, 20.0f, false);
    Mtx_Identity(&mv);
    Mtx_Translate(&mv, 0.3f * (float)((frame + c) % 5) - 0.6f, 0.0f, -2.2f, true);
    Mtx_RotateY(&mv, 0.05f * (float)frame + 0.4f * c, true);
    Mtx_RotateX(&mv, 0.03f * (float)frame, true);
    Mtx_Scale(&mv, 1.6f, 1.6f, 1.6f);
    C3D_DepthTest(true, GPU_GREATER, GPU_WRITE_ALL);
    set_tint(0.1f * (c % 4), 0.4f, 0.9f - 0.05f * c, 1.0f);
    set_matrices(&proj, &mv);
    C3D_DrawArrays(GPU_TRIANGLES, CUBE_FIRST, CUBE_COUNT);
    // Depth probes over the whole target, colour only: GREATER at 0.25 and LESS at 0.75 show any
    // depth the pass kept or replaced differently (the poison value 0.37 fails both).
    C3D_Mtx id0;
    Mtx_Identity(&id0);
    C3D_AlphaBlend(GPU_BLEND_ADD, GPU_BLEND_ADD, GPU_SRC_ALPHA, GPU_ONE_MINUS_SRC_ALPHA, GPU_SRC_ALPHA,
                   GPU_ONE_MINUS_SRC_ALPHA);
    Mtx_Identity(&mv);
    Mtx_Translate(&mv, 0.0f, 0.0f, -0.25f, true);
    C3D_DepthTest(true, GPU_GREATER, GPU_WRITE_COLOR);
    set_tint(0.1f, 0.8f, 0.8f, 0.5f);
    set_matrices(&id0, &mv);
    C3D_DrawArrays(GPU_TRIANGLES, QUAD_FIRST, QUAD_COUNT);
    Mtx_Identity(&mv);
    Mtx_Translate(&mv, 0.0f, 0.0f, -0.75f, true);
    C3D_DepthTest(true, GPU_LESS, GPU_WRITE_COLOR);
    set_tint(0.8f, 0.1f, 0.8f, 0.5f);
    set_matrices(&id0, &mv);
    C3D_DrawArrays(GPU_TRIANGLES, QUAD_FIRST, QUAD_COUNT);
    // Stencil probes: colour where the stencil holds 2, and where its high bits are clear.
    Mtx_Identity(&mv);
    Mtx_Translate(&mv, 0.0f, 0.0f, -0.6f, true);
    C3D_DepthTest(false, GPU_ALWAYS, GPU_WRITE_COLOR);
    C3D_StencilTest(true, GPU_EQUAL, 2, 0xFF, 0x00);
    set_tint(0.2f, 0.9f, 0.3f, 0.5f);
    set_matrices(&id0, &mv);
    C3D_DrawArrays(GPU_TRIANGLES, QUAD_FIRST, QUAD_COUNT);
    C3D_StencilTest(true, GPU_EQUAL, 0x00, 0xF0, 0x00);
    set_tint(0.9f, 0.9f, 0.9f, 0.3f);
    C3D_DrawArrays(GPU_TRIANGLES, QUAD_FIRST, QUAD_COUNT);
    C3D_StencilTest(false, GPU_ALWAYS, 0, 0, 0);
    // Blended band reading the old colour.
    C3D_Mtx id;
    Mtx_Identity(&id);
    Mtx_Identity(&mv);
    Mtx_Translate(&mv, -0.5f + 0.02f * (float)(frame % 50), 0.0f, -0.9f, true);
    Mtx_Scale(&mv, 0.35f, 1.2f, 1.0f);
    C3D_DepthTest(false, GPU_ALWAYS, GPU_WRITE_COLOR);
    C3D_AlphaBlend(GPU_BLEND_ADD, GPU_BLEND_ADD, GPU_SRC_ALPHA, GPU_ONE_MINUS_SRC_ALPHA, GPU_SRC_ALPHA,
                   GPU_ONE_MINUS_SRC_ALPHA);
    set_tint(1.0f, 1.0f, 0.2f, 0.4f);
    set_matrices(&id, &mv);
    C3D_DrawArrays(GPU_TRIANGLES, QUAD_FIRST, QUAD_COUNT);
#if COVER_STENCIL_BAND
    // Stencil written under a moving band (1 or 0x31 by frame): the plane is real (not E07's
    // virtual plane), and the tests of cases 7 and 13 and the probes read what earlier frames wrote.
    Mtx_Identity(&mv);
    Mtx_Translate(&mv, 0.0f, -0.6f + 0.03f * (float)(frame % 40), -0.8f, true);
    Mtx_Scale(&mv, 1.2f, 0.3f, 1.0f);
    C3D_AlphaBlend(GPU_BLEND_ADD, GPU_BLEND_ADD, GPU_ONE, GPU_ZERO, GPU_ONE, GPU_ZERO);
    C3D_StencilTest(true, GPU_ALWAYS, (frame & 1) ? 0x31 : 1, 0xFF, 0xFF);
    C3D_StencilOp(GPU_STENCIL_KEEP, GPU_STENCIL_KEEP, GPU_STENCIL_REPLACE);
    set_tint(0.9f, 0.2f, 0.6f, 1.0f);
    set_matrices(&id, &mv);
    C3D_DrawArrays(GPU_TRIANGLES, QUAD_FIRST, QUAD_COUNT);
#endif
    default_state();
}

int main(void) {
    gfxInitDefault();
    C3D_Init(C3D_DEFAULT_CMDBUF_SIZE * 4);
    C3D_RenderTarget* top = C3D_RenderTargetCreate(240, 400, GPU_RB_RGBA8, GPU_RB_DEPTH24_STENCIL8);
    C3D_RenderTargetSetOutput(top, GFX_TOP, GFX_LEFT,
                              GX_TRANSFER_FLIP_VERT(0) | GX_TRANSFER_OUT_TILED(0) |
                                  GX_TRANSFER_RAW_COPY(0) | GX_TRANSFER_IN_FORMAT(GX_TRANSFER_FMT_RGBA8) |
                                  GX_TRANSFER_OUT_FORMAT(GX_TRANSFER_FMT_RGB8) |
                                  GX_TRANSFER_SCALING(GX_TRANSFER_SCALE_NO));

    vshader_dvlb = DVLB_ParseFile((u32*)vshader_shbin, vshader_shbin_size);
    shaderProgramInit(&program);
    shaderProgramSetVsh(&program, &vshader_dvlb->DVLE[0]);
    C3D_BindProgram(&program);
    uLoc_projection = shaderInstanceGetUniformLocation(program.vertexShader, "projection");
    uLoc_modelView = shaderInstanceGetUniformLocation(program.vertexShader, "modelView");
    uLoc_tint = shaderInstanceGetUniformLocation(program.vertexShader, "tint");
    C3D_AttrInfo* attr = C3D_GetAttrInfo();
    AttrInfo_Init(attr);
    AttrInfo_AddLoader(attr, 0, GPU_FLOAT, 3);
    AttrInfo_AddLoader(attr, 1, GPU_FLOAT, 2);
    AttrInfo_AddLoader(attr, 2, GPU_FLOAT, 3);
    vbo = linearAlloc(sizeof(verts));
    memcpy(vbo, verts, sizeof(verts));
    C3D_BufInfo* buf = C3D_GetBufInfo();
    BufInfo_Init(buf);
    BufInfo_Add(buf, vbo, sizeof(vertex), 3, 0x210);
    indices = linearAlloc(8);
    const u8 idx[6] = {46, 47, 48, 48, 49, 46};
    memcpy(indices, idx, 6);

    // Leaves: alpha holes for the alpha test case.
    u32* data = linearAlloc(64 * 64 * 4);
    for (u32 y = 0; y < 64; y++)
        for (u32 x = 0; x < 64; x++) {
            const int dx = (int)x - 32, dy = (int)y - 32;
            const u32 a = ((dx * dx + dy * dy) % 97 < 48) ? 0xFF : 0x20;
            data[tiled_index(x, y, 64)] = (0x20u << 24) | (0xC0u << 16) | (0x30u << 8) | a;
        }
    C3D_TexInit(&tex_leaves, 64, 64, GPU_RGBA8);
    C3D_TexUpload(&tex_leaves, data);
    C3D_TexSetFilter(&tex_leaves, GPU_NEAREST, GPU_NEAREST);
    linearFree(data);

    for (int c = 0; c < NUM_CASES; c++) {
        C3D_TexInitVRAM(&case_tex[c], 64, 64, GPU_RGB565);
        C3D_TexSetFilter(&case_tex[c], GPU_NEAREST, GPU_NEAREST);
        case_rt[c] = C3D_RenderTargetCreateFromTex(&case_tex[c], GPU_TEXFACE_2D, 0, GPU_RB_DEPTH24_STENCIL8);
    }

    u32 frame = 0;
    while (aptMainLoop()) {
        hidScanInput();
        if (hidKeysDown() & KEY_START)
            break;
        C3D_FrameBegin(C3D_FRAME_SYNCDRAW);
        if (frame == 0) {
            // Known starting contents (a memory fill each), then a pass with a stencil written.
            for (int c = 0; c < NUM_CASES; c++) {
                C3D_RenderTargetClear(case_rt[c], C3D_CLEAR_ALL, 0x3050A0FF, 0);
            }
        }
        for (int c = 0; c < NUM_CASES; c++) {
            C3D_FrameDrawOn(case_rt[c]);
            default_state();
            draw_case(c, frame);
            draw_probes(c, frame);
        }
        C3D_RenderTargetClear(top, C3D_CLEAR_ALL, 0x202020FF, 0);
        C3D_FrameDrawOn(top);
        default_state();
        C3D_CullFace(GPU_CULL_NONE);
        env_textured();
        C3D_Mtx ortho, mv;
        Mtx_OrthoTilt(&ortho, 0.0f, 400.0f, 0.0f, 240.0f, 0.0f, 1.0f, true);
        set_tint(1.0f, 1.0f, 1.0f, 1.0f);
        for (int c = 0; c < NUM_CASES; c++) {
            const float x = 8.0f + 66.0f * (float)(c % 6);
            const float y = 20.0f + 66.0f * (float)(c / 6);
            Mtx_Identity(&mv);
            // Left-handed OrthoTilt: z in [0, 1] is visible (rbstress_mk7d draws its HUD at -0.5, clipped).
            Mtx_Translate(&mv, x + 32.0f, y + 32.0f, 0.5f, true);
            Mtx_Scale(&mv, 32.0f, 32.0f, 1.0f);
            set_matrices(&ortho, &mv);
            C3D_TexBind(0, &case_tex[c]);
            C3D_DrawArrays(GPU_TRIANGLES, QUAD_FIRST, QUAD_COUNT);
        }
        C3D_FrameEnd(0);
        frame++;
    }
    C3D_Fini();
    gfxExit();
    return 0;
}
