// rbstress_decal (series 16, lot 4): rbstress_mk7f with its decal step replaced by custom depth maps
// whose result is visible (see render_top, step 3).
// rbstress_mk7f (variant of rbstress_mk7d: the bottom screen is drawn in two halves, the first
// after the top screen's transfer, the second at the start of the next frame, on the same target and
// render area, then transferred: a render pass still open when the frame ends and resumed after it)
// rbstress_mk7d (MK7's one-surface layout: both screens drawn into one 240x400 colour and depth-stencil
// buffer, the top screen drawn and transferred first, then the bottom screen in rows 0-319 and those rows
// transferred): deterministic PICA200 workload for the Azahar work harness (RewindBox).
// Mirrors the structure measured on Mario Kart 7 (RGB565 colour, D24S8 depth, a 3D top screen with
// overdraw, a 3D bottom screen, display transfers every frame) and exercises the paths a renderer
// change can break: depth maps (identity, polygon offset, W-buffer), alpha test, stencil, blending,
// scissor (both modes), fragment lighting, clears by draw and by memory fill.
// Animation depends only on the frame counter, never on time.
#include <3ds.h>
#include <citro3d.h>
#include <string.h>
#include "vshader_shbin.h"

#define TRANSFER_FLAGS                                                                         \
    (GX_TRANSFER_FLIP_VERT(0) | GX_TRANSFER_OUT_TILED(0) | GX_TRANSFER_RAW_COPY(0) |           \
     GX_TRANSFER_IN_FORMAT(GX_TRANSFER_FMT_RGB565) | GX_TRANSFER_OUT_FORMAT(GX_TRANSFER_FMT_RGB565) | \
     GX_TRANSFER_SCALING(GX_TRANSFER_SCALE_NO))

typedef struct {
    float pos[3];
    float tc[2];
    float nrm[3];
} vertex;

static const vertex cube_quad[] = {
    // cube: +Z
    {{-0.5f, -0.5f, +0.5f}, {0, 0}, {0, 0, +1}}, {{+0.5f, -0.5f, +0.5f}, {1, 0}, {0, 0, +1}},
    {{+0.5f, +0.5f, +0.5f}, {1, 1}, {0, 0, +1}}, {{+0.5f, +0.5f, +0.5f}, {1, 1}, {0, 0, +1}},
    {{-0.5f, +0.5f, +0.5f}, {0, 1}, {0, 0, +1}}, {{-0.5f, -0.5f, +0.5f}, {0, 0}, {0, 0, +1}},
    // -Z
    {{-0.5f, -0.5f, -0.5f}, {0, 0}, {0, 0, -1}}, {{-0.5f, +0.5f, -0.5f}, {1, 0}, {0, 0, -1}},
    {{+0.5f, +0.5f, -0.5f}, {1, 1}, {0, 0, -1}}, {{+0.5f, +0.5f, -0.5f}, {1, 1}, {0, 0, -1}},
    {{+0.5f, -0.5f, -0.5f}, {0, 1}, {0, 0, -1}}, {{-0.5f, -0.5f, -0.5f}, {0, 0}, {0, 0, -1}},
    // +X
    {{+0.5f, -0.5f, -0.5f}, {0, 0}, {+1, 0, 0}}, {{+0.5f, +0.5f, -0.5f}, {1, 0}, {+1, 0, 0}},
    {{+0.5f, +0.5f, +0.5f}, {1, 1}, {+1, 0, 0}}, {{+0.5f, +0.5f, +0.5f}, {1, 1}, {+1, 0, 0}},
    {{+0.5f, -0.5f, +0.5f}, {0, 1}, {+1, 0, 0}}, {{+0.5f, -0.5f, -0.5f}, {0, 0}, {+1, 0, 0}},
    // -X
    {{-0.5f, -0.5f, -0.5f}, {0, 0}, {-1, 0, 0}}, {{-0.5f, -0.5f, +0.5f}, {1, 0}, {-1, 0, 0}},
    {{-0.5f, +0.5f, +0.5f}, {1, 1}, {-1, 0, 0}}, {{-0.5f, +0.5f, +0.5f}, {1, 1}, {-1, 0, 0}},
    {{-0.5f, +0.5f, -0.5f}, {0, 1}, {-1, 0, 0}}, {{-0.5f, -0.5f, -0.5f}, {0, 0}, {-1, 0, 0}},
    // +Y
    {{-0.5f, +0.5f, -0.5f}, {0, 0}, {0, +1, 0}}, {{-0.5f, +0.5f, +0.5f}, {1, 0}, {0, +1, 0}},
    {{+0.5f, +0.5f, +0.5f}, {1, 1}, {0, +1, 0}}, {{+0.5f, +0.5f, +0.5f}, {1, 1}, {0, +1, 0}},
    {{+0.5f, +0.5f, -0.5f}, {0, 1}, {0, +1, 0}}, {{-0.5f, +0.5f, -0.5f}, {0, 0}, {0, +1, 0}},
    // -Y
    {{-0.5f, -0.5f, -0.5f}, {0, 0}, {0, -1, 0}}, {{+0.5f, -0.5f, -0.5f}, {1, 0}, {0, -1, 0}},
    {{+0.5f, -0.5f, +0.5f}, {1, 1}, {0, -1, 0}}, {{+0.5f, -0.5f, +0.5f}, {1, 1}, {0, -1, 0}},
    {{-0.5f, -0.5f, +0.5f}, {0, 1}, {0, -1, 0}}, {{-0.5f, -0.5f, -0.5f}, {0, 0}, {0, -1, 0}},
    // quad in the XY plane, facing +Z (36..41)
    {{-1.0f, -1.0f, 0.0f}, {0, 0}, {0, 0, 1}}, {{+1.0f, -1.0f, 0.0f}, {1, 0}, {0, 0, 1}},
    {{+1.0f, +1.0f, 0.0f}, {1, 1}, {0, 0, 1}}, {{+1.0f, +1.0f, 0.0f}, {1, 1}, {0, 0, 1}},
    {{-1.0f, +1.0f, 0.0f}, {0, 1}, {0, 0, 1}}, {{-1.0f, -1.0f, 0.0f}, {0, 0}, {0, 0, 1}},
};
#define CUBE_FIRST 0
#define CUBE_COUNT 36
#define QUAD_FIRST 36
#define QUAD_COUNT 6

static DVLB_s* vshader_dvlb;
static shaderProgram_s program;
static int uLoc_projection, uLoc_modelView, uLoc_tint;
static C3D_Tex tex_checker, tex_leaves, tex_dynamic;
static u32* dyn_data;
static u32 stencil_probe; // read back by the CPU from the depth-stencil buffers (D24S8)
static C3D_LightEnv lightEnv;
static C3D_Light light;
static C3D_LightLut lut_spec;
static C3D_FogLut fog_lut;
static void* vbo;

// Index of pixel (x, y) in an 8x8-tiled, Morton-ordered PICA texture.
static u32 tiled_index(u32 x, u32 y, u32 w) {
    const u32 m = (x & 1) | ((y & 1) << 1) | ((x & 2) << 1) | ((y & 2) << 2) | ((x & 4) << 2) |
                  ((y & 4) << 3);
    return ((y >> 3) * (w >> 3) + (x >> 3)) * 64 + m;
}

static void make_textures(void) {
    const u32 w = 64, h = 64;
    u32* data = linearAlloc(w * h * 4);
    for (u32 y = 0; y < h; y++)
        for (u32 x = 0; x < w; x++) {
            const int c = ((x >> 3) ^ (y >> 3)) & 1;
            const u32 r = c ? 0xE0 : 0x30, g = (x * 4) & 0xFF, b = (y * 4) & 0xFF;
            data[tiled_index(x, y, w)] = (r << 24) | (g << 16) | (b << 8) | 0xFF;
        }
    C3D_TexInit(&tex_checker, w, h, GPU_RGBA8);
    C3D_TexUpload(&tex_checker, data);
    C3D_TexSetFilter(&tex_checker, GPU_LINEAR, GPU_NEAREST);
    C3D_TexSetWrap(&tex_checker, GPU_REPEAT, GPU_REPEAT);
    // Leaves: alpha pattern for the alpha test (holes where alpha < 0x80).
    for (u32 y = 0; y < h; y++)
        for (u32 x = 0; x < w; x++) {
            const int dx = (int)x - 32, dy = (int)y - 32;
            const int ring = (dx * dx + dy * dy) % 97;
            const u32 a = (ring < 48) ? 0xFF : 0x20;
            data[tiled_index(x, y, w)] = (0x20u << 24) | (0xC0u << 16) | (0x30u << 8) | a;
        }
    C3D_TexInit(&tex_leaves, w, h, GPU_RGBA8);
    C3D_TexUpload(&tex_leaves, data);
    C3D_TexSetFilter(&tex_leaves, GPU_NEAREST, GPU_NEAREST);
    linearFree(data);
    // Dynamic texture, rewritten by the CPU every frame (an animated texture uploaded mid-frame).
    dyn_data = linearAlloc(32 * 32 * 4);
    C3D_TexInit(&tex_dynamic, 32, 32, GPU_RGBA8);
    C3D_TexSetFilter(&tex_dynamic, GPU_NEAREST, GPU_NEAREST);
}

static void update_dynamic_texture(u32 frame) {
    for (u32 y = 0; y < 32; y++)
        for (u32 x = 0; x < 32; x++) {
            const u32 v = ((x + frame) ^ (y * 3)) & 0xFF;
            dyn_data[tiled_index(x, y, 32)] = (v << 24) | ((255 - v) << 16) | ((frame * 5) & 0xFF) << 8 | 0xFF;
        }
    C3D_TexUpload(&tex_dynamic, dyn_data);
}

static void env_unlit_textured(void) {
    C3D_TexEnv* env = C3D_GetTexEnv(0);
    C3D_TexEnvInit(env);
    C3D_TexEnvSrc(env, C3D_Both, GPU_TEXTURE0, GPU_PRIMARY_COLOR, 0);
    C3D_TexEnvFunc(env, C3D_Both, GPU_MODULATE);
    C3D_TexEnvInit(C3D_GetTexEnv(1));
}

static void env_flat(void) {
    C3D_TexEnv* env = C3D_GetTexEnv(0);
    C3D_TexEnvInit(env);
    C3D_TexEnvSrc(env, C3D_Both, GPU_PRIMARY_COLOR, 0, 0);
    C3D_TexEnvFunc(env, C3D_Both, GPU_REPLACE);
    C3D_TexEnvInit(C3D_GetTexEnv(1));
}

static void env_lit_textured(void) {
    C3D_TexEnv* env = C3D_GetTexEnv(0);
    C3D_TexEnvInit(env);
    C3D_TexEnvSrc(env, C3D_Both, GPU_FRAGMENT_PRIMARY_COLOR, GPU_FRAGMENT_SECONDARY_COLOR, 0);
    C3D_TexEnvFunc(env, C3D_Both, GPU_ADD);
    env = C3D_GetTexEnv(1);
    C3D_TexEnvInit(env);
    C3D_TexEnvSrc(env, C3D_Both, GPU_PREVIOUS, GPU_TEXTURE0, 0);
    C3D_TexEnvFunc(env, C3D_RGB, GPU_MODULATE);
    C3D_TexEnvFunc(env, C3D_Alpha, GPU_REPLACE);
}

static void set_tint(float r, float g, float b, float a) {
    C3D_FVUnifSet(GPU_VERTEX_SHADER, uLoc_tint, r, g, b, a);
}

static void draw_object(const C3D_Mtx* proj, const C3D_Mtx* view, float x, float y, float z,
                        float sx, float sy, float sz, float rot, int first, int count) {
    C3D_Mtx mv = *view;
    Mtx_Translate(&mv, x, y, z, true);
    Mtx_RotateY(&mv, rot, true);
    Mtx_Scale(&mv, sx, sy, sz);
    C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_projection, proj);
    C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_modelView, &mv);
    C3D_DrawArrays(GPU_TRIANGLES, first, count);
}

static void draw_fullscreen(float depth_z) {
    C3D_Mtx id, mv;
    Mtx_Identity(&id);
    Mtx_Identity(&mv);
    Mtx_Translate(&mv, 0.0f, 0.0f, depth_z, true);
    C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_projection, &id);
    C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_modelView, &mv);
    C3D_DrawArrays(GPU_TRIANGLES, QUAD_FIRST, QUAD_COUNT);
}

static void scene_init(void) {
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

    vbo = linearAlloc(sizeof(cube_quad));
    memcpy(vbo, cube_quad, sizeof(cube_quad));
    C3D_BufInfo* buf = C3D_GetBufInfo();
    BufInfo_Init(buf);
    BufInfo_Add(buf, vbo, sizeof(vertex), 3, 0x210);

    make_textures();

    static const C3D_Material material = {
        {0.2f, 0.2f, 0.2f}, {0.6f, 0.6f, 0.6f}, {0.5f, 0.5f, 0.5f}, {0, 0, 0}, {0, 0, 0},
    };
    C3D_LightEnvInit(&lightEnv);
    C3D_LightEnvMaterial(&lightEnv, &material);
    LightLut_Phong(&lut_spec, 30.0f);
    FogLut_Exp(&fog_lut, 0.08f, 1.5f, 0.1f, 200.0f);
    C3D_LightEnvLut(&lightEnv, GPU_LUT_D0, GPU_LUTINPUT_NH, false, &lut_spec);
    C3D_LightInit(&light, &lightEnv);
}

static void render_top(u32 frame, C3D_RenderTarget* target) {
    C3D_FrameDrawOn(target);
    const float t = (float)frame / 60.0f;
    C3D_Mtx proj, view, ortho;
    Mtx_PerspTilt(&proj, C3D_AngleFromDegrees(55.0f), C3D_AspectRatioTop, 0.1f, 200.0f, false);
    Mtx_OrthoTilt(&ortho, 0.0f, 400.0f, 0.0f, 240.0f, 0.0f, 1.0f, true);
    Mtx_Identity(&view);
    Mtx_Translate(&view, 0.0f, -1.5f, -4.0f - 2.0f * t, true);
    Mtx_RotateY(&view, 0.15f * t, true);

    C3D_CullFace(GPU_CULL_BACK_CCW);
    C3D_LightEnvBind(NULL);
    C3D_TexBind(0, &tex_checker);

    // 1. Sky: a clear by draw (depth func always, writes the far value 0), as without memory fills.
    env_flat();
    set_tint(0.35f, 0.55f, 0.85f, 1.0f);
    C3D_DepthTest(true, GPU_ALWAYS, GPU_WRITE_ALL);
    draw_fullscreen(0.0f);

    // 2. Ground: large textured quad.
    C3D_DepthTest(true, GPU_GREATER, GPU_WRITE_ALL);
    env_unlit_textured();
    set_tint(0.8f, 0.8f, 0.8f, 1.0f);
    {
        C3D_Mtx mv = view;
        Mtx_RotateX(&mv, -M_PI / 2, true);
        Mtx_Scale(&mv, 60.0f, 60.0f, 1.0f);
        C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_projection, &proj);
        C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_modelView, &mv);
        C3D_DrawArrays(GPU_TRIANGLES, QUAD_FIRST, QUAD_COUNT);
    }

    // 3. (rbstress_decal) Custom depth maps whose result is visible, PICA depth map applied in
    // the vertex shader or in the fragment shader (series 16, lot 4): decals biased toward the
    // camera, fogged; a half-transparent decal as large as the ground (crosses the near plane);
    // a long decal crossing the far plane; a scale other than -1; depths above 1 and below 0
    // (clamped by the PICA). Then the identity map again.
    C3D_FogGasMode(GPU_FOG, GPU_PLAIN_DENSITY, false);
    C3D_FogColor(0x68B0D8);
    C3D_FogLutBind(&fog_lut);
    C3D_DepthMap(true, -1.0f, 0.00004f);
    set_tint(0.9f, 0.3f, 0.2f, 1.0f);
    for (int i = 0; i < 8; i++) {
        C3D_Mtx mv = view;
        Mtx_Translate(&mv, -3.5f + i, 0.0f, -6.0f - 3.0f * (i & 3), true);
        Mtx_RotateX(&mv, -M_PI / 2, true);
        Mtx_Scale(&mv, 0.4f, 0.4f, 1.0f);
        C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_projection, &proj);
        C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_modelView, &mv);
        C3D_DrawArrays(GPU_TRIANGLES, QUAD_FIRST, QUAD_COUNT);
    }
    C3D_FogGasMode(GPU_NO_FOG, GPU_PLAIN_DENSITY, false);
    C3D_AlphaBlend(GPU_BLEND_ADD, GPU_BLEND_ADD, GPU_SRC_ALPHA, GPU_ONE_MINUS_SRC_ALPHA,
                   GPU_SRC_ALPHA, GPU_ONE_MINUS_SRC_ALPHA);
    C3D_DepthTest(true, GPU_GREATER, GPU_WRITE_COLOR);
    C3D_DepthMap(true, -1.0f, 0.00002f);
    set_tint(0.2f, 0.9f, 0.3f, 0.4f);
    {
        C3D_Mtx mv = view;
        Mtx_RotateX(&mv, -M_PI / 2, true);
        Mtx_Scale(&mv, 60.0f, 60.0f, 1.0f);
        C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_projection, &proj);
        C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_modelView, &mv);
        C3D_DrawArrays(GPU_TRIANGLES, QUAD_FIRST, QUAD_COUNT);
    }
    set_tint(1.0f, 0.9f, 0.1f, 0.7f);
    {
        C3D_Mtx mv = view;
        Mtx_Translate(&mv, 0.0f, 0.0f, -200.0f, true);
        Mtx_RotateX(&mv, -M_PI / 2, true);
        Mtx_Scale(&mv, 3.0f, 90.0f, 1.0f);
        C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_projection, &proj);
        C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_modelView, &mv);
        C3D_DrawArrays(GPU_TRIANGLES, QUAD_FIRST, QUAD_COUNT);
    }
    C3D_AlphaBlend(GPU_BLEND_ADD, GPU_BLEND_ADD, GPU_ONE, GPU_ZERO, GPU_ONE, GPU_ZERO);
    C3D_DepthTest(true, GPU_GREATER, GPU_WRITE_ALL);
    env_unlit_textured();
    set_tint(0.7f, 0.5f, 0.9f, 1.0f);
    C3D_DepthMap(true, -0.9f, 0.05f);
    draw_object(&proj, &view, 2.2f, 0.6f, -7.0f, 1.0f, 1.0f, 1.0f, 0.4f * t, CUBE_FIRST, CUBE_COUNT);
    C3D_DepthMap(true, -1.0f, 1.0f);
    draw_object(&proj, &view, -0.6f, 1.2f, 1.5f + 2.0f * t, 0.5f, 0.5f, 0.5f, t, CUBE_FIRST, CUBE_COUNT);
    C3D_DepthTest(true, GPU_GEQUAL, GPU_WRITE_ALL);
    C3D_DepthMap(true, -1.0f, -0.01f);
    draw_object(&proj, &view, -2.5f, 3.0f, -14.0f, 1.5f, 1.5f, 1.5f, 0.3f * t, CUBE_FIRST, CUBE_COUNT);
    C3D_DepthTest(true, GPU_GREATER, GPU_WRITE_ALL);
    env_flat();
    C3D_DepthMap(true, -1.0f, 0.0f);

    // 4. Lit, textured cubes: rows alternately front to back and back to front (overdraw).
    C3D_LightEnvBind(&lightEnv);
    {
        C3D_FVec lpos = FVec4_New(2.0f, 4.0f, -2.0f, 1.0f);
        C3D_LightPosition(&light, &lpos);
    }
    env_lit_textured();
    set_tint(1, 1, 1, 1);
    for (int row = 0; row < 8; row++) {
        for (int k = 0; k < 12; k++) {
            const int col = (row & 1) ? k : 11 - k;
            const float z = -3.0f - 2.2f * col;
            const float x = -4.4f + 1.25f * row;
            draw_object(&proj, &view, x, 0.6f + 0.15f * (col & 3), z, 1.0f, 1.2f + 0.1f * (row & 3),
                        1.0f, 0.3f * t + 0.2f * row + 0.1f * col, CUBE_FIRST, CUBE_COUNT);
        }
    }
    C3D_LightEnvBind(NULL);

    // 4b. An animated texture rewritten this frame, drawn in the middle of the pass.
    update_dynamic_texture(frame);
    C3D_TexBind(0, &tex_dynamic);
    env_unlit_textured();
    set_tint(1, 1, 1, 1);
    for (int i = 0; i < 4; i++)
        draw_object(&proj, &view, -2.0f + 1.3f * i, 3.2f, -9.0f, 0.5f, 0.5f, 1.0f, 0.0f,
                    QUAD_FIRST, QUAD_COUNT);
    C3D_TexBind(0, &tex_checker);

    // 5. W-buffered objects.
    C3D_DepthMap(false, -1.0f, 0.0f);
    env_unlit_textured();
    set_tint(0.6f, 0.9f, 0.6f, 1.0f);
    for (int i = 0; i < 4; i++)
        draw_object(&proj, &view, -1.5f + i, 2.6f, -8.0f - 1.5f * i, 0.8f, 0.8f, 0.8f, t + i,
                    CUBE_FIRST, CUBE_COUNT);
    C3D_DepthMap(true, -1.0f, 0.0f);

    // 6. Alpha-tested foliage (discard).
    C3D_TexBind(0, &tex_leaves);
    C3D_AlphaTest(true, GPU_GREATER, 0x80);
    C3D_CullFace(GPU_CULL_NONE);
    set_tint(1, 1, 1, 1);
    for (int i = 0; i < 10; i++)
        draw_object(&proj, &view, -5.0f + 1.1f * i, 1.2f, -5.0f - 1.7f * i, 0.9f, 1.4f, 1.0f,
                    0.5f * i, QUAD_FIRST, QUAD_COUNT);
    C3D_AlphaTest(false, GPU_ALWAYS, 0);
    C3D_TexBind(0, &tex_checker);

    // 7. Stencil: write 1 under a quad, then draw a cube only where the stencil is 1.
    C3D_StencilTest(true, GPU_ALWAYS, 1, 0xFF, 0xFF);
    C3D_StencilOp(GPU_STENCIL_KEEP, GPU_STENCIL_KEEP, GPU_STENCIL_REPLACE);
    set_tint(0.2f, 0.2f, 0.2f, 1.0f);
    draw_object(&proj, &view, 1.0f, 1.0f, -4.5f, 0.8f, 0.8f, 1.0f, 0.0f, QUAD_FIRST, QUAD_COUNT);
    C3D_StencilTest(true, GPU_EQUAL, 1, 0xFF, 0x00);
    C3D_StencilOp(GPU_STENCIL_KEEP, GPU_STENCIL_KEEP, GPU_STENCIL_KEEP);
    C3D_DepthTest(true, GPU_ALWAYS, GPU_WRITE_COLOR);
    set_tint(1.0f, 0.9f, 0.1f, 1.0f);
    draw_object(&proj, &view, 1.0f, 1.0f, -4.4f, 1.6f, 1.6f, 0.2f, t, CUBE_FIRST, CUBE_COUNT);
    C3D_StencilTest(false, GPU_ALWAYS, 0, 0, 0);
    C3D_DepthTest(true, GPU_GREATER, GPU_WRITE_ALL);

    // 8. Scissor, both modes.
    C3D_SetScissor(GPU_SCISSOR_NORMAL, 20, 40, 200, 300);
    set_tint(0.9f, 0.5f, 0.9f, 1.0f);
    draw_object(&proj, &view, -2.0f, 1.8f, -6.0f, 1.5f, 1.5f, 1.5f, -t, CUBE_FIRST, CUBE_COUNT);
    C3D_SetScissor(GPU_SCISSOR_INVERT, 60, 120, 180, 280);
    set_tint(0.4f, 0.9f, 0.9f, 1.0f);
    draw_object(&proj, &view, 2.5f, 1.8f, -7.0f, 1.5f, 1.5f, 1.5f, t, CUBE_FIRST, CUBE_COUNT);
    C3D_SetScissor(GPU_SCISSOR_DISABLE, 0, 0, 0, 0);

    // 9. Particles: alpha blended, depth tested, no depth write.
    C3D_AlphaBlend(GPU_BLEND_ADD, GPU_BLEND_ADD, GPU_SRC_ALPHA, GPU_ONE_MINUS_SRC_ALPHA,
                   GPU_SRC_ALPHA, GPU_ONE_MINUS_SRC_ALPHA);
    C3D_DepthTest(true, GPU_GREATER, GPU_WRITE_COLOR);
    env_flat();
    for (int i = 0; i < 48; i++) {
        const float a = 0.25f + 0.5f * ((i * 7) % 11) / 11.0f;
        set_tint(1.0f, 0.6f + 0.02f * (i % 16), 0.2f, a);
        draw_object(&proj, &view, -3.0f + 0.13f * i, 0.5f + 0.05f * ((i * 5 + frame) % 40),
                    -4.0f - 0.2f * (i % 20), 0.35f, 0.35f, 1.0f, 0.0f, QUAD_FIRST, QUAD_COUNT);
    }
    C3D_ColorLogicOp(GPU_LOGICOP_COPY);
    C3D_DepthTest(true, GPU_GREATER, GPU_WRITE_ALL);

    // 10. HUD: 2D quads without depth test.
    C3D_DepthTest(false, GPU_ALWAYS, GPU_WRITE_COLOR);
    C3D_CullFace(GPU_CULL_NONE);
    set_tint(0.1f + (float)(stencil_probe & 0xF) / 20.0f, 0.1f + (float)((stencil_probe >> 4) & 0xF) / 20.0f,
             0.1f + (float)((stencil_probe >> 8) & 0xF) / 20.0f, 1.0f);
    {
        C3D_Mtx id;
        Mtx_Identity(&id);
        for (int i = 0; i < 6; i++) {
            C3D_Mtx mv;
            Mtx_Identity(&mv);
            Mtx_Translate(&mv, 30.0f + 60.0f * i, 220.0f, -0.5f, true);
            Mtx_Scale(&mv, 22.0f, 10.0f, 1.0f);
            C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_projection, &ortho);
            C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_modelView, &mv);
            C3D_DrawArrays(GPU_TRIANGLES, QUAD_FIRST, QUAD_COUNT);
        }
        (void)id;
    }
    C3D_CullFace(GPU_CULL_BACK_CCW);
}

static void render_bottom(u32 frame, C3D_RenderTarget* target, int part) {
    C3D_FrameDrawOn(target);
    C3D_SetViewport(0, 0, 240, 320);
    const float t = (float)frame / 60.0f;
    C3D_Mtx proj, view;
    Mtx_PerspTilt(&proj, C3D_AngleFromDegrees(60.0f), C3D_AspectRatioBot, 0.1f, 100.0f, false);
    Mtx_Identity(&view);
    Mtx_Translate(&view, 0.0f, 0.0f, -18.0f, true);
    Mtx_RotateX(&view, M_PI / 2.4f, true);
    Mtx_RotateY(&view, 0.1f * t, true);

    C3D_LightEnvBind(NULL);
    C3D_TexBind(0, &tex_checker);
    C3D_CullFace(GPU_CULL_BACK_CCW);
    C3D_AlphaTest(false, GPU_ALWAYS, 0);
    C3D_AlphaBlend(GPU_BLEND_ADD, GPU_BLEND_ADD, GPU_ONE, GPU_ZERO, GPU_ONE, GPU_ZERO);
    C3D_StencilTest(false, GPU_ALWAYS, 0, 0, 0);
    C3D_SetScissor(GPU_SCISSOR_DISABLE, 0, 0, 0, 0);
    if (part == 2) {
        C3D_DepthTest(true, GPU_GREATER, GPU_WRITE_ALL);
        env_unlit_textured();
        goto second_half;
    }
    env_flat();
    set_tint(0.13f, 0.19f, 0.25f, 1.0f);
    C3D_DepthTest(true, GPU_ALWAYS, GPU_WRITE_ALL);
    draw_fullscreen(0.0f); // clear by draw over the viewport (colour and depth)
    C3D_DepthTest(true, GPU_GREATER, GPU_WRITE_ALL);
    env_unlit_textured();
    set_tint(0.5f, 0.7f, 0.5f, 1.0f);
    {
        C3D_Mtx mv = view;
        Mtx_RotateX(&mv, -M_PI / 2, true);
        Mtx_Scale(&mv, 12.0f, 12.0f, 1.0f);
        C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_projection, &proj);
        C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_modelView, &mv);
        C3D_DrawArrays(GPU_TRIANGLES, QUAD_FIRST, QUAD_COUNT);
    }
    set_tint(0.9f, 0.9f, 0.2f, 1.0f);
    for (int i = 0; i < 12; i++)
        draw_object(&proj, &view, -6.0f + 0.5f * i, 0.5f, -3.0f + 0.25f * ((i * 3) % 24), 0.4f,
                    1.0f, 0.4f, t + i, CUBE_FIRST, CUBE_COUNT);
    return;
second_half:
    set_tint(0.9f, 0.9f, 0.2f, 1.0f);
    for (int i = 12; i < 24; i++)
        draw_object(&proj, &view, -6.0f + 0.5f * i, 0.5f, -3.0f + 0.25f * ((i * 3) % 24), 0.4f,
                    1.0f, 0.4f, t + i, CUBE_FIRST, CUBE_COUNT);
    if (frame % 40 >= 20 && frame % 40 < 24) {
        // Stencil written for a few frames only, on a buffer otherwise left at its clear value.
        C3D_StencilTest(true, GPU_ALWAYS, 2, 0xFF, 0xFF);
        C3D_StencilOp(GPU_STENCIL_KEEP, GPU_STENCIL_KEEP, GPU_STENCIL_REPLACE);
        set_tint(0.2f, 0.2f, 0.6f, 1.0f);
        draw_object(&proj, &view, 0.0f, 1.0f, 0.0f, 3.0f, 3.0f, 1.0f, 0.0f, QUAD_FIRST, QUAD_COUNT);
        C3D_StencilTest(true, GPU_EQUAL, 2, 0xFF, 0x00);
        C3D_StencilOp(GPU_STENCIL_KEEP, GPU_STENCIL_KEEP, GPU_STENCIL_KEEP);
        set_tint(1.0f, 1.0f, 1.0f, 1.0f);
        draw_object(&proj, &view, 0.0f, 1.5f, 0.0f, 4.0f, 0.5f, 4.0f, t, CUBE_FIRST, CUBE_COUNT);
        C3D_StencilTest(false, GPU_ALWAYS, 0, 0, 0);
    }
    C3D_DepthTest(false, GPU_ALWAYS, GPU_WRITE_COLOR);
    env_flat();
    set_tint(1.0f, 0.2f, 0.2f, 1.0f);
    {
        C3D_Mtx ortho, mv;
        Mtx_OrthoTilt(&ortho, 0.0f, 320.0f, 0.0f, 240.0f, 0.0f, 1.0f, true);
        Mtx_Identity(&mv);
        Mtx_Translate(&mv, 160.0f + 40.0f * (float)((frame % 60) - 30) / 30.0f, 120.0f, -0.5f, true);
        Mtx_Scale(&mv, 6.0f, 6.0f, 1.0f);
        C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_projection, &ortho);
        C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_modelView, &mv);
        C3D_DrawArrays(GPU_TRIANGLES, QUAD_FIRST, QUAD_COUNT);
    }
}

int main(void) {
    gfxInit(GSP_RGB565_OES, GSP_RGB565_OES, false);
    C3D_Init(C3D_DEFAULT_CMDBUF_SIZE * 2);
    // MK7 layout, one surface: both screens are drawn into the same 240x400 colour and
    // depth-stencil buffers. The top screen is drawn and transferred first, then the bottom
    // screen is drawn into its first 320 rows (240x320 viewport) and those rows are transferred.
    C3D_RenderTarget* rt = C3D_RenderTargetCreate(240, 400, GPU_RB_RGB565, GPU_RB_DEPTH24_STENCIL8);
    // No automatic output: both transfers are issued by hand, in MK7's order.
    scene_init();

    u32 frame = 0;
    while (aptMainLoop()) {
        hidScanInput();
        if (hidKeysDown() & KEY_START)
            break;
        C3D_FrameBegin(C3D_FRAME_SYNCDRAW);
        if (frame % 32 == 7 || frame == 23) {
            // Read the stencil bytes of the previous frame's depth-stencil buffer (the emulator
            // has to download it): the result tints a HUD quad, so a wrong stencil shows.
            u32 acc = 0;
            volatile u8* ds = (volatile u8*)rt->frameBuf.depthBuf;
            GSPGPU_InvalidateDataCache((void*)ds, 240 * 400 * 4);
            for (u32 i = 0; i < 240 * 400; i += 997)
                acc = acc * 31 + ds[i * 4 + 3];
            stencil_probe = acc;
        }
        if (frame & 1) {
        // Second half of the bottom screen begun in the previous frame (same target and area),
        // then its transfer, before the top screen overwrites those rows.
        render_bottom(frame - 1, rt, 2);
        C3D_FrameSplit(0);
        {
            // MK7: the transfer reads only the rows the bottom screen was drawn into. The 240x320
            // viewport covers the last 320 rows of the buffer in memory (the PICA's y axis goes
            // up): skip the first 80 (a multiple of the 8-row tiles, 2 bytes per RGB565 pixel).
            C3D_FrameBuf view = rt->frameBuf;
            view.colorBuf = (u8*)rt->frameBuf.colorBuf + 80 * 240 * 2;
            view.height = 320;
            C3D_FrameBufTransfer(&view, GFX_BOTTOM, GFX_LEFT, TRANSFER_FLAGS);
        }
        }
        // Top: no memory fill (the sky resets colour and depth).
        render_top(frame, rt);
        // The top screen leaves the surface before the bottom screen overwrites its first rows.
        C3D_FrameSplit(0);
        C3D_FrameBufTransfer(&rt->frameBuf, GFX_TOP, GFX_LEFT, TRANSFER_FLAGS);
        if (!(frame & 1)) {
            // First half of the bottom screen: its render pass is still open when the frame ends.
            C3D_FrameSplit(0);
            render_bottom(frame, rt, 1);
        }
        C3D_FrameEnd(0);
        // Not linked to a render target: both screens are swapped here.
        gfxScreenSwapBuffers(GFX_TOP, false);
        gfxScreenSwapBuffers(GFX_BOTTOM, false);
        frame++;
    }
    C3D_Fini();
    gfxExit();
    return 0;
}
