// rbstress_hazards: deterministic PICA200 workload for the Azahar work harness (RewindBox).
// Exercises the texture paths the render pass prologue (uploads and new surfaces recorded before the
// pass) and the descriptor set reuse depend on: a texture rewritten and first used in the middle of a
// pass, a texture rewritten twice in one pass (bound in between: the second upload must end the
// pass), a texture created in the middle of a pass, alternating and repeated bindings (A, B, A, A),
// two textures in one draw, and a texture used by an earlier pass of the same frame and rewritten
// before the next one. Each rewrite changes the texels with the frame counter, so a texel read before
// or after the wrong upload changes the image. Animation depends only on the frame counter.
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
    C3D_LightEnvLut(&lightEnv, GPU_LUT_D0, GPU_LUTINPUT_NH, false, &lut_spec);
    C3D_LightInit(&light, &lightEnv);
}


static C3D_Tex tex_a, tex_b, tex_c, tex_d, tex_e;
static u32 *data_c, *data_d, *data_e;
static bool tex_e_ready;

static void fill(u32* data, u32 frame, u32 salt) {
    for (u32 y = 0; y < 32; y++)
        for (u32 x = 0; x < 32; x++) {
            const u32 v = ((x * (salt + 1) + frame * 3) ^ (y * 5 + salt * 17)) & 0xFF;
            data[tiled_index(x, y, 32)] =
                (v << 24) | (((v * 7 + salt * 40) & 0xFF) << 16) | (((frame * 9 + salt) & 0xFF) << 8) | 0xFF;
        }
}

static void hazard_textures(void) {
    u32* tmp = linearAlloc(32 * 32 * 4);
    C3D_Tex* fixed[2] = {&tex_a, &tex_b};
    for (int i = 0; i < 2; i++) {
        fill(tmp, 1000 + i * 77, 9 + i);
        C3D_TexInit(fixed[i], 32, 32, GPU_RGBA8);
        C3D_TexUpload(fixed[i], tmp);
        C3D_TexSetFilter(fixed[i], GPU_NEAREST, GPU_NEAREST);
    }
    linearFree(tmp);
    data_c = linearAlloc(32 * 32 * 4);
    data_d = linearAlloc(32 * 32 * 4);
    data_e = linearAlloc(32 * 32 * 4);
    C3D_TexInit(&tex_c, 32, 32, GPU_RGBA8);
    C3D_TexSetFilter(&tex_c, GPU_NEAREST, GPU_NEAREST);
    C3D_TexInit(&tex_d, 32, 32, GPU_RGBA8);
    C3D_TexSetFilter(&tex_d, GPU_LINEAR, GPU_NEAREST);
}

static void env_two_textures(void) {
    C3D_TexEnv* env = C3D_GetTexEnv(0);
    C3D_TexEnvInit(env);
    C3D_TexEnvSrc(env, C3D_Both, GPU_TEXTURE0, GPU_TEXTURE1, 0);
    C3D_TexEnvFunc(env, C3D_Both, GPU_MODULATE);
    C3D_TexEnvInit(C3D_GetTexEnv(1));
}

static void quad(const C3D_Mtx* ortho, float x, float y, float w, float h) {
    C3D_Mtx mv;
    Mtx_Identity(&mv);
    // Left-handed orthographic projection with near 0 and far 1: z must be in [0, 1].
    Mtx_Translate(&mv, x, y, 0.5f, true);
    Mtx_Scale(&mv, w, h, 1.0f);
    C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_projection, ortho);
    C3D_FVUnifMtx4x4(GPU_VERTEX_SHADER, uLoc_modelView, &mv);
    C3D_DrawArrays(GPU_TRIANGLES, QUAD_FIRST, QUAD_COUNT);
}

static void render_hazards(u32 frame, C3D_RenderTarget* target, bool second_pass) {
    C3D_FrameDrawOn(target);
    C3D_Mtx ortho;
    Mtx_OrthoTilt(&ortho, 0.0f, 400.0f, 0.0f, 240.0f, 0.0f, 1.0f, true);
    C3D_CullFace(GPU_CULL_NONE);
    C3D_DepthTest(true, GPU_ALWAYS, GPU_WRITE_ALL);
    C3D_LightEnvBind(NULL);
    env_flat();
    set_tint(0.1f + 0.05f * second_pass, 0.12f, 0.2f, 1.0f);
    draw_fullscreen(0.0f); // clear by draw
    env_unlit_textured();
    set_tint(1, 1, 1, 1);
    const float o = second_pass ? 8.0f : 0.0f;
    // A, B, A, A: alternating and repeated bindings.
    C3D_TexBind(0, &tex_a);
    quad(&ortho, 40 + o, 200, 30, 24);
    C3D_TexBind(0, &tex_b);
    quad(&ortho, 110 + o, 200, 30, 24);
    C3D_TexBind(0, &tex_a);
    quad(&ortho, 180 + o, 200, 30, 24);
    quad(&ortho, 250 + o, 200, 30, 24);
    if (second_pass) {
        // C was drawn by the first pass of this frame: rewritten before this pass draws it.
        fill(data_c, frame, 3);
        C3D_TexUpload(&tex_c, data_c);
        C3D_FrameSplit(0);
        C3D_TexBind(0, &tex_c);
        quad(&ortho, 320, 140, 40, 40);
        return;
    }
    // C: rewritten, then first drawn in the middle of the pass.
    fill(data_c, frame, 1);
    C3D_TexUpload(&tex_c, data_c);
    C3D_FrameSplit(0);
    C3D_TexBind(0, &tex_c);
    quad(&ortho, 60, 120, 40, 40);
    // D: rewritten, drawn, rewritten again and drawn again in the same pass. (Without a wait for
    // the GPU, which citro3d's frame model does not offer here, both writes reach memory before the
    // emulator runs the first list: both draws then read the second content.)
    fill(data_d, frame, 2);
    C3D_TexUpload(&tex_d, data_d);
    C3D_FrameSplit(0);
    C3D_TexBind(0, &tex_d);
    quad(&ortho, 160, 120, 40, 40);
    C3D_FrameSplit(0);
    fill(data_d, frame + 500, 4);
    C3D_TexUpload(&tex_d, data_d);
    C3D_FrameSplit(0);
    quad(&ortho, 260, 120, 40, 40);
    // E: created in the middle of a pass at frame 30, then drawn every frame.
    if (frame == 30 && !tex_e_ready) {
        fill(data_e, 30, 5);
        C3D_TexInit(&tex_e, 32, 32, GPU_RGBA8);
        C3D_TexSetFilter(&tex_e, GPU_NEAREST, GPU_NEAREST);
        C3D_TexUpload(&tex_e, data_e);
        tex_e_ready = true;
        C3D_FrameSplit(0);
    }
    if (tex_e_ready) {
        C3D_TexBind(0, &tex_e);
        quad(&ortho, 340, 120, 30, 30);
    }
    // Two textures in one draw: A on unit 0, C on unit 1.
    env_two_textures();
    C3D_TexBind(0, &tex_a);
    C3D_TexBind(1, &tex_c);
    quad(&ortho, 200, 50, 80, 30);
    C3D_TexBind(1, NULL);
    env_unlit_textured();
    // B again after C: a set seen two draws earlier.
    C3D_TexBind(0, &tex_b);
    quad(&ortho, 330, 50, 30, 24);
}

int main(void) {
    gfxInit(GSP_RGB565_OES, GSP_RGB565_OES, false);
    C3D_Init(C3D_DEFAULT_CMDBUF_SIZE * 2);
    C3D_RenderTarget* top = C3D_RenderTargetCreate(240, 400, GPU_RB_RGB565, GPU_RB_DEPTH24_STENCIL8);
    C3D_RenderTarget* bot = C3D_RenderTargetCreate(240, 320, GPU_RB_RGB565, GPU_RB_DEPTH24_STENCIL8);
    C3D_RenderTargetSetOutput(top, GFX_TOP, GFX_LEFT, TRANSFER_FLAGS);
    C3D_RenderTargetSetOutput(bot, GFX_BOTTOM, GFX_LEFT, TRANSFER_FLAGS);
    scene_init();
    hazard_textures();

    u32 frame = 0;
    while (aptMainLoop()) {
        hidScanInput();
        if (hidKeysDown() & KEY_START)
            break;
        C3D_FrameBegin(C3D_FRAME_SYNCDRAW);
        render_hazards(frame, top, false);
        C3D_FrameSplit(0);
        render_hazards(frame, bot, true);
        C3D_FrameEnd(0);
        frame++;
    }
    C3D_Fini();
    gfxExit();
    return 0;
}
