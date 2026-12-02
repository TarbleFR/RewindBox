/* Deterministic PlayStation workloads for the RewindBox Beetle PSX HW bench (tools/beetle_bench).
 * Built as a stand-in BIOS (never a console's BIOS): one program per WORKLOAD, each frame synchronised
 * on vertical blank, all state advanced by the frame counter only (images are a function of the frame).
 *
 *   1 poly3d   : double-buffered 320x240 3D scene, textured 4-bit CLUT terrain, gouraud cubes, semi-
 *                transparent water, transforms in fixed point on the CPU (Lightrec work), OT sorting
 *   2 sprites2d: 320x240 tile map of 16x16 sprites (8-bit CLUT), 96 moving 32x32 sprites, per-frame
 *                animated tile and CLUT uploads (CPU -> VRAM), semi-transparent HUD, lines
 *   3 feedback : render-to-texture (offscreen 15-bit page sampled the same frame), VRAM -> VRAM copy,
 *                previous frame read back as a semi-transparent texture (framebuffer feedback)
 *   4 fmv24    : 24-bit display, a 320x240 picture uploaded every frame (MDEC-like movie output)
 *   5 hires480 : 640x480 interlaced 3D scene (largest scanout), drawn to one buffer
 *   6 poly3d30 : workload 1 at 30 fps (flip every second vertical blank: every other frame has no
 *                GPU command, the core hands its previous picture over again); held out of the metric
 *   7 smc      : self-modifying code rewritten by 32/16/8-bit stores after it ran (adversarial check
 *                of the dynarec's code invalidation against the interpreter); held out of the metric
 *   8 ioload   : a load helper used on RAM, then on hardware registers (adversarial check of the
 *                dynarec's guarded loads against the interpreter); held out of the metric
 *   9 blank    : workload 1 with the display off 4 frames out of 16 (loading screens); held out
 */
#include "psx.h"

u32 g_ot[OT_LEN];
u32 g_pkt[PKT_WORDS];
u32 g_pkt_used;
s16 g_sin[1024];
static u32 g_frame;

void *memset(void *d, int c, unsigned n) {
  u8 *p = d;
  while (n--) *p++ = (u8)c;
  return d;
}
void *memcpy(void *d, const void *s, unsigned n) {
  u8 *p = d;
  const u8 *q = s;
  while (n--) *p++ = *q++;
  return d;
}

/* ---------------------------------------------------------------- textures */
static u16 g_tex[256 * 256 / 4]; /* 4-bit texture 256x256 = 64x256 halfwords */
static u16 g_tex8[128 * 128 / 2]; /* 8-bit texture 128x128 */
static u16 g_clut16[16];
static u16 g_clut256[256];
static u16 g_tile[32 * 32];
static u16 g_line24[480 * 2];

static void upload_textures(void) {
  /* 4-bit checker/noise texture at VRAM (640,0) page, CLUT at (0,480) */
  for (int y = 0; y < 256; y++)
    for (int x = 0; x < 64; x++) {
      u16 v = 0;
      for (int k = 0; k < 4; k++) {
        int px = x * 4 + k;
        int idx = (((px >> 4) ^ (y >> 4)) & 1) * 8 + ((px * 3 + y * 5) >> 3 & 7);
        v |= (u16)(idx << (k * 4));
      }
      g_tex[y * 64 + x] = v;
    }
  load_image(640, 0, 64, 256, g_tex);
  for (int i = 0; i < 16; i++) g_clut16[i] = (u16)((i * 2) | ((31 - i * 2) << 5) | ((i & 3) << 13));
  g_clut16[0] = 0; /* transparent */
  load_image(0, 480, 16, 1, g_clut16);
  /* 8-bit texture at (704,0): 128x128 texels = 64 halfwords per row */
  for (int y = 0; y < 128; y++)
    for (int x = 0; x < 64; x++) {
      int a = (x * 2 + y) & 255, b = (x * 2 + 1 + (y >> 1)) & 255;
      g_tex8[y * 64 + x] = (u16)(a | (b << 8));
    }
  load_image(704, 0, 64, 128, g_tex8);
  for (int i = 0; i < 256; i++) g_clut256[i] = (u16)(((i >> 3) & 31) | (((i * 7) >> 3 & 31) << 5) | ((31 - (i >> 3)) << 10));
  g_clut256[0] = 0;
  load_image(0, 481, 256, 1, g_clut256);
}

/* ---------------------------------------------------------------- 3D helpers (fixed point, Q12) */
typedef struct { s32 x, y, z; } V3;
static s32 g_m[9];
static void rot_matrix(int ax, int ay) {
  s32 sx = isin(ax), cx = icos(ax), sy = isin(ay), cy = icos(ay);
  g_m[0] = cy; g_m[1] = 0; g_m[2] = sy;
  g_m[3] = (sx * sy) >> 12; g_m[4] = cx; g_m[5] = -(sx * cy) >> 12;
  g_m[6] = -(cx * sy) >> 12; g_m[7] = sx; g_m[8] = (cx * cy) >> 12;
}
/* Rotates and projects; returns 0 when behind the camera. */
static int project(const V3 *v, int cx, int cy, int scale, s32 *sx, s32 *sy, s32 *sz) {
  s32 x = (g_m[0] * v->x + g_m[1] * v->y + g_m[2] * v->z) >> 12;
  s32 y = (g_m[3] * v->x + g_m[4] * v->y + g_m[5] * v->z) >> 12;
  s32 z = ((g_m[6] * v->x + g_m[7] * v->y + g_m[8] * v->z) >> 12) + 900;
  if (z < 64) return 0;
  *sx = cx + (x * scale) / z;
  *sy = cy + (y * scale) / z;
  *sz = z;
  return 1;
}

static void add_gouraud_tri(int z, s32 *x, s32 *y, u32 c0, u32 c1, u32 c2, int semi) {
  u32 *p = prim(z, 6);
  p[0] = ((semi ? 0x32u : 0x30u) << 24) | c0;
  p[1] = xy(x[0], y[0]);
  p[2] = c1;
  p[3] = xy(x[1], y[1]);
  p[4] = c2;
  p[5] = xy(x[2], y[2]);
}
static void add_tex_quad(int z, s32 *x, s32 *y, int u0, int v0, int du, int dv, u32 page, u32 cl, u32 color, int semi) {
  u32 *p = prim(z, 9);
  p[0] = ((semi ? 0x2Eu : 0x2Cu) << 24) | color;
  p[1] = xy(x[0], y[0]);
  p[2] = (cl << 16) | ((u32)v0 << 8) | (u32)u0;
  p[3] = xy(x[1], y[1]);
  p[4] = (page << 16) | ((u32)v0 << 8) | (u32)(u0 + du);
  p[5] = xy(x[2], y[2]);
  p[6] = ((u32)(v0 + dv) << 8) | (u32)u0;
  p[7] = xy(x[3], y[3]);
  p[8] = ((u32)(v0 + dv) << 8) | (u32)(u0 + du);
}

/* A 3D scene into the OT for a w x h screen. Terrain grid (textured), cube cluster (gouraud),
 * water layer (semi-transparent). */
static void scene3d(int w, int h, int frame) {
  const int cx = w / 2, cy = h / 2, scale = w;
  rot_matrix(80 + (frame & 63), frame * 3);
  /* terrain 14 x 10 quads */
  for (int gz = 0; gz < 10; gz++)
    for (int gx = 0; gx < 14; gx++) {
      s32 X[4], Y[4], Z[4];
      int ok = 1;
      for (int k = 0; k < 4; k++) {
        int vx = (gx + (k & 1)) * 80 - 560, vz = (gz + (k >> 1)) * 80 - 400;
        int hgt = (isin(vx + frame * 4) + icos(vz * 2)) >> 7;
        V3 v = {vx, 160 + hgt, vz};
        ok &= project(&v, cx, cy, scale, &X[k], &Y[k], &Z[k]);
      }
      if (!ok) continue;
      int z = (Z[0] + Z[3]) >> 4;
      add_tex_quad(OT_LEN - 1 - (z > OT_LEN - 1 ? OT_LEN - 1 : z), X, Y, (gx * 16) & 0xFF, (gz * 16) & 0xFF, 63, 63,
                   tpage(640, 0, 0, 0), clut(0, 480), rgb(128, 128, 128), 0);
    }
  /* cube cluster: 36 cubes x 12 triangles */
  static const s8 cv[8][3] = {{-1, -1, -1}, {1, -1, -1}, {-1, 1, -1}, {1, 1, -1}, {-1, -1, 1}, {1, -1, 1}, {-1, 1, 1}, {1, 1, 1}};
  static const u8 ct[12][3] = {{0, 1, 2}, {1, 3, 2}, {4, 6, 5}, {5, 6, 7}, {0, 2, 4}, {2, 6, 4},
                               {1, 5, 3}, {3, 5, 7}, {0, 4, 1}, {1, 4, 5}, {2, 3, 6}, {3, 7, 6}};
  for (int c = 0; c < 36; c++) {
    int ox = ((c % 6) - 3) * 150 + 60, oz = ((c / 6) - 3) * 150 + 60;
    int oy = -60 + (isin(frame * 8 + c * 64) >> 6);
    s32 X[8], Y[8], Z[8];
    int ok = 1;
    for (int k = 0; k < 8; k++) {
      V3 v = {ox + cv[k][0] * 40, oy + cv[k][1] * 40, oz + cv[k][2] * 40};
      ok &= project(&v, cx, cy, scale, &X[k], &Y[k], &Z[k]);
    }
    if (!ok) continue;
    for (int t = 0; t < 12; t++) {
      s32 tx[3] = {X[ct[t][0]], X[ct[t][1]], X[ct[t][2]]}, ty[3] = {Y[ct[t][0]], Y[ct[t][1]], Y[ct[t][2]]};
      s32 cross = (tx[1] - tx[0]) * (ty[2] - ty[0]) - (ty[1] - ty[0]) * (tx[2] - tx[0]);
      if (cross <= 0) continue; /* back face */
      int z = (Z[ct[t][0]] + Z[ct[t][1]] + Z[ct[t][2]]) / 24;
      add_gouraud_tri(OT_LEN - 1 - (z > OT_LEN - 1 ? OT_LEN - 1 : z), tx, ty, rgb(255 - c * 5, 40 + t * 15, c * 7),
                      rgb(40, 200, 255 - t * 10), rgb(c * 6, 255, 90), (c % 7) == 0);
    }
  }
  /* water: semi-transparent quads near the front */
  for (int i = 0; i < 6; i++) {
    s32 X[4] = {i * w / 6, (i + 1) * w / 6, i * w / 6, (i + 1) * w / 6};
    s32 Y[4] = {h * 3 / 4, h * 3 / 4, h, h};
    add_tex_quad(2, X, Y, (frame + i * 8) & 0xFF, 0, 63, 31, tpage(640, 0, 0, 1), clut(0, 480), rgb(60, 90, 160), 1);
  }
}

/* ---------------------------------------------------------------- workloads */
static int g_blank_period; /* workload 9: display off 4 frames out of every g_blank_period */
/* vsyncs_per_frame 2: a 30 fps game, whose second vertical blank interval has no GPU command. */
static void run_poly3d(int vsyncs_per_frame) {
  display_init(1, 0, 0);
  upload_textures();
  int cur = 0;
  for (;;) {
    int by = cur ? 240 : 0;
    ot_clear();
    scene3d(320, 240, (int)g_frame);
    draw_env(0, by, 320, 240, 1);
    fill_rect(0, by, 320, 240, rgb(20, 24, 40));
    ot_draw();
    draw_sync();
    for (int v = 0; v < vsyncs_per_frame; v++) vsync();
    display_at(0, by);
    if (g_blank_period) GP1 = 0x03000000u | ((g_frame % (u32)g_blank_period) >= (u32)g_blank_period - 4u ? 1u : 0u);
    cur ^= 1;
    g_frame++;
  }
}

static void run_sprites2d(void) {
  display_init(1, 0, 0);
  upload_textures();
  int cur = 0;
  for (;;) {
    int by = cur ? 240 : 0;
    /* animated tile (15-bit) at (768,0) and CLUT cycling, as games do every frame */
    for (int i = 0; i < 32 * 32; i++) g_tile[i] = (u16)(((i + g_frame) & 31) | (((i >> 5) + g_frame * 2) & 31) << 5);
    load_image(768, 0, 32, 32, g_tile);
    for (int i = 1; i < 256; i++) g_clut256[i] = (u16)((((i + g_frame) >> 3) & 31) | (((i * 7) >> 3 & 31) << 5) | ((31 - (i >> 3)) << 10));
    load_image(0, 481, 256, 1, g_clut256);
    ot_clear();
    /* tile map: 20 x 15 tiles of 16x16, 8-bit texture page (704,0) */
    int sx = (int)(g_frame * 2) & 15;
    for (int ty = 0; ty < 15; ty++)
      for (int tx = 0; tx < 21; tx++) {
        u32 *p = prim(OT_LEN - 1, 3);
        p[0] = 0x7C808080u;
        p[1] = xy(tx * 16 - sx, ty * 16);
        p[2] = (clut(0, 481) << 16) | (u32)(((tx * 16 + ty * 32) & 0x70) << 8) | (u32)((tx * 16) & 0x70);
      }
    /* the tile map's texture page */
    {
      u32 *p = prim(OT_LEN - 1, 1);
      p[0] = 0xE1000400u | tpage(704, 0, 1, 0) | 0x200u;
    }
    /* 96 moving sprites 32x32, 15-bit animated tile, half of them semi-transparent */
    for (int i = 0; i < 96; i++) {
      int x = (int)((i * 37 + g_frame * (1 + (i & 3))) % 300), y = (int)((i * 53 + (isin(g_frame * 6 + i * 40) >> 7) + 240) % 220);
      u32 *p = prim(OT_LEN / 2 - (i & 63), 4);
      p[0] = ((i & 1) ? 0x66000000u : 0x64000000u) | rgb(128, 128, 128);
      p[1] = xy(x, y);
      p[2] = 0;
      p[3] = xy(32, 32);
    }
    {
      u32 *p = prim(OT_LEN / 2 + 1, 1);
      p[0] = 0xE1000400u | tpage(768, 0, 2, 1) | 0x200u;
    }
    /* HUD: semi-transparent bars and lines */
    for (int i = 0; i < 4; i++) {
      u32 *p = prim(1, 3);
      p[0] = 0x62000000u | rgb(30 + i * 40, 30, 90);
      p[1] = xy(8, 8 + i * 12);
      p[2] = xy(120 + (int)((g_frame * (i + 1)) % 80), 8);
    }
    for (int i = 0; i < 24; i++) {
      u32 *p = prim(0, 3);
      p[0] = 0x40000000u | rgb(255, 255 - i * 8, i * 10);
      p[1] = xy(160 + (isin(g_frame * 5 + i * 42) >> 6), 120 + (icos(g_frame * 5 + i * 42) >> 6));
      p[2] = xy(160 + (isin(g_frame * 5 + i * 42 + 300) >> 6), 120 + (icos(g_frame * 5 + i * 42 + 300) >> 6));
    }
    draw_env(0, by, 320, 240, 1);
    fill_rect(0, by, 320, 240, rgb(10, 50, 30));
    ot_draw();
    draw_sync();
    vsync();
    display_at(0, by);
    cur ^= 1;
    g_frame++;
  }
}

static void run_feedback(void) {
  display_init(1, 0, 0);
  upload_textures();
  int cur = 0;
  for (;;) {
    int by = cur ? 256 : 0, fy = cur ? 0 : 256; /* back buffer, front buffer (page-aligned) */
    /* 1) render a small scene into an offscreen 15-bit page at (832,256) 192x192 */
    ot_clear();
    scene3d(192, 192, (int)g_frame * 2);
    draw_env(832, 256, 192, 192, 0);
    fill_rect(832, 256, 192, 192, rgb(80, 20, 20));
    ot_draw();
    draw_sync();
    /* 2) copy a corner of it with a VRAM -> VRAM copy */
    {
      u32 c[4] = {0x80000000u, xy(832, 256), xy(832, 448), xy(64, 48)};
      gp0_words(c, 4);
    }
    /* 3) main frame: previous frame as a semi-transparent full-screen texture (feedback), then
          the offscreen render drawn as a textured quad (render to texture) */
    ot_clear();
    {
      s32 X[4] = {0, 320, 0, 320}, Y[4] = {0, 0, 240, 240};
      /* front buffer page: 15-bit, (0, fy), 4 quads of 64 px wide pages would be exact; one
         64-wide strip per page */
      for (int pg = 0; pg < 5; pg++) {
        s32 PX[4] = {pg * 64, pg * 64 + 64, pg * 64, pg * 64 + 64};
        s32 PY[4] = {2, 2, 238, 238};
        add_tex_quad(OT_LEN - 1, PX, PY, 0, 2, 63, 235, tpage(pg * 64, fy, 2, 0), 0,
                     rgb(120, 120, 120), 1);
      }
      (void)X; (void)Y;
    }
    {
      int a = (int)g_frame * 4;
      s32 X[4] = {64 + (isin(a) >> 8), 256 + (icos(a) >> 8), 64 - (icos(a) >> 8), 256 - (isin(a) >> 8)};
      s32 Y[4] = {24, 24 + (isin(a + 100) >> 8), 216, 216 - (icos(a) >> 8)};
      /* the 192x192 offscreen render, from its 15-bit texture page at (832,256) */
      add_tex_quad(10, X, Y, 0, 0, 191, 191, tpage(832, 256, 2, 0), 0, rgb(128, 128, 128), 0);
    }
    draw_env(0, by, 320, 240, 1);
    fill_rect(0, by, 320, 240, rgb(0, 0, 0));
    ot_draw();
    draw_sync();
    vsync();
    display_at(0, by);
    cur ^= 1;
    g_frame++;
  }
}

static void run_fmv24(void) {
  display_init(1, 0, 1);
  GP1 = 0x05000000;
  for (;;) {
    /* one 24-bit picture 320x240 = 480 halfwords per line, uploaded line by line groups */
    for (int y = 0; y < 240; y += 2) {
      for (int l = 0; l < 2; l++) {
        u8 *b = (u8 *)&g_line24[l * 480];
        for (int x = 0; x < 320; x++) {
          int r = (x + (int)g_frame * 3) & 255, g = (y + l + (isin((int)g_frame * 4 + x) >> 6)) & 255;
          int bl = ((x ^ (y + l)) + (int)g_frame) & 255;
          b[x * 3] = (u8)r;
          b[x * 3 + 1] = (u8)g;
          b[x * 3 + 2] = (u8)bl;
        }
      }
      load_image(0, y, 480, 2, g_line24);
    }
    vsync();
    g_frame++;
  }
}

static void run_hires480(void) {
  display_init(3, 1, 0);
  upload_textures();
  for (;;) {
    ot_clear();
    scene3d(640, 480, (int)g_frame);
    draw_env(0, 0, 640, 480, 1);
    fill_rect(0, 0, 640, 480, rgb(30, 20, 50));
    ot_draw();
    draw_sync();
    vsync();
    g_frame++;
  }
}

#pragma GCC diagnostic ignored "-Wunused-function"
/* Workload 7 (adversarial, held out of the metric): self-modifying code. A function in RAM
 * (addiu v0, zero, imm; jr ra; nop), called through its uncached KSEG1 alias so that no
 * instruction cache is involved, is rewritten many times per frame after it has run (and been
 * compiled), through a store helper whose pointer is sometimes RAM and sometimes the GPU port
 * (32-bit stores), and by 16-bit and 8-bit stores of its immediate. Every result feeds the colour
 * of the frame: a stale compiled copy shows as a different picture than the interpreter's. */
static u32 g_smc_fn[4] __attribute__((aligned(16)));
static volatile u32 *g_store_sink;
__attribute__((noinline)) static void store32(volatile u32 *p, u32 v) { *p = v; }
typedef u32 (*smc_fn_t)(void);
static void run_smc(void) {
  display_init(1, 0, 0);
  for (;;) {
    volatile u32 *fn = (volatile u32 *)(((u32)g_smc_fn & 0x1FFFFFFF) | 0xA0000000u);
    smc_fn_t call = (smc_fn_t)fn;
    u32 acc = 0;
    fn[1] = 0x03E00008; /* jr ra */
    fn[2] = 0;          /* nop */
    for (int k = 0; k < 96; k++) {
      u32 imm = (g_frame * 7u + (u32)k * 13u) & 0x7FFF;
      switch (k % 3) {
        case 0:
          store32(fn, 0x24020000u | imm); /* addiu v0, zero, imm (32-bit store, generic helper) */
          break;
        case 1:
          *(volatile u16 *)fn = (u16)imm; /* 16-bit store of the immediate */
          *(volatile u16 *)((u32)fn + 2) = 0x2402;
          break;
        default:
          *(volatile u8 *)fn = (u8)imm; /* 8-bit stores */
          *(volatile u8 *)((u32)fn + 1) = (u8)(imm >> 8);
          *(volatile u8 *)((u32)fn + 2) = 0x02;
          *(volatile u8 *)((u32)fn + 3) = 0x24;
          break;
      }
      acc = acc * 31u + call();
      acc += call(); /* run the same code twice */
    }
    /* the helper's other use: GPU commands */
    gpu_wait_idle();
    store32(&GP0, 0xE1000400u);
    draw_env(0, 0, 320, 240, 0);
    fill_rect(0, 0, 320, 240, rgb(acc & 0xFF, (acc >> 8) & 0xFF, (acc >> 16) & 0xFF));
    fill_rect(16 * (int)(acc & 15), 16, 32, 32, rgb(255, 255, 255));
    g_store_sink = &GP0;
    draw_sync();
    vsync();
    g_frame++;
  }
}

/* Workload 8 (adversarial, held out of the metric): one load helper first used on RAM for many
 * calls (the dynarec compiles its load as a direct memory access), then on hardware registers whose
 * values are known (DMA control, interrupt mask, a DMA channel address). The value it returns must
 * equal a plain read; the frame's colour shows every mismatch. */
static u32 g_buf8[64];
__attribute__((noinline)) static u32 load32(volatile u32 *p) { return *p; }
__attribute__((noinline)) static u32 load_sum(volatile u32 *p, u32 n) {
  u32 s = 0;
  for (u32 i = 0; i < n; i++) s = s * 3u + load32(p);
  return s;
}
static void run_ioload(void) {
  display_init(1, 0, 0);
  for (int i = 0; i < 64; i++) g_buf8[i] = 0x01010101u * (u32)i;
  for (;;) {
    u32 acc = 0, bad = 0;
    for (int k = 0; k < 256; k++) acc = acc * 7u + load32(&g_buf8[(k + (int)g_frame) & 63]);
    D2_MADR = 0x00012340u + (g_frame & 0xFF) * 16u;
    u32 v1 = load32(&DPCR), w1 = DPCR;
    u32 v2 = load32(&I_MASK), w2 = I_MASK;
    u32 v3 = load32(&D2_MADR), w3 = D2_MADR;
    u32 v4 = load_sum(&D2_MADR, 5), w4 = 0;
    for (int i = 0; i < 5; i++) w4 = w4 * 3u + w3;
    bad = (v1 != w1) | ((v2 != w2) << 1) | ((v3 != w3) << 2) | ((v4 != w4) << 3);
    for (int k = 0; k < 64; k++) acc = acc * 5u + load32(&g_buf8[k]);
    draw_env(0, 0, 320, 240, 0);
    fill_rect(0, 0, 320, 240, bad ? rgb(255, 0, 0) : rgb(0, 160, 0));
    fill_rect(16 * (int)(bad & 15), 16, 32, 32, rgb(255, 255, 255));
    fill_rect(16 * (int)(acc & 15), 96, 32, 32, rgb(0, 0, 255));
    draw_sync();
    vsync();
    g_frame++;
  }
}

int main(void) {
  sin_init();
#if WORKLOAD == 1
  run_poly3d(1);
#elif WORKLOAD == 2
  run_sprites2d();
#elif WORKLOAD == 3
  run_feedback();
#elif WORKLOAD == 4
  run_fmv24();
#elif WORKLOAD == 5
  run_hires480();
#elif WORKLOAD == 6
  run_poly3d(2);
#elif WORKLOAD == 7
  run_smc();
#elif WORKLOAD == 8
  run_ioload();
#elif WORKLOAD == 9
  g_blank_period = 16;
  run_poly3d(1);
#else
#error WORKLOAD
#endif
  return 0;
}
