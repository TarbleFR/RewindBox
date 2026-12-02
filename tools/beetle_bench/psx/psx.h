/* Minimal PlayStation hardware access for the RewindBox Beetle bench programs (no SDK, no BIOS
 * calls). GPU commands go through DMA channel 2 (linked lists and blocks) as games send them. */
#ifndef RB_PSX_H
#define RB_PSX_H

typedef unsigned int u32;
typedef int s32;
typedef unsigned short u16;
typedef short s16;
typedef unsigned char u8;
typedef signed char s8;

#define IO32(a) (*(volatile u32 *)(a))
#define GP0 IO32(0x1F801810)
#define GP1 IO32(0x1F801814)
#define GPUSTAT IO32(0x1F801814)
#define I_STAT IO32(0x1F801070)
#define I_MASK IO32(0x1F801074)
#define DPCR IO32(0x1F8010F0)
#define D2_MADR IO32(0x1F8010A0)
#define D2_BCR IO32(0x1F8010A4)
#define D2_CHCR IO32(0x1F8010A8)

void *memset(void *d, int c, unsigned n);
void *memcpy(void *d, const void *s, unsigned n);

static inline void gpu_wait_idle(void) { while (!(GPUSTAT & (1u << 26))) {} }
static inline void gpu_wait_dma(void) { while (!(GPUSTAT & (1u << 28))) {} }
static inline void dma2_wait(void) { while (D2_CHCR & (1u << 24)) {} }

/* One GP0 command written by the CPU (idle GPU first, then all its words). */
static inline void gp0_words(const u32 *w, int n) {
  gpu_wait_idle();
  for (int i = 0; i < n; i++) GP0 = w[i];
}
static inline void gp0_1(u32 a) { gp0_words(&a, 1); }

/* Waits for the start of vertical blank (I_STAT bit 0, acknowledged). */
static inline void vsync(void) {
  I_STAT = ~1u;
  while (!(I_STAT & 1u)) {}
  I_STAT = ~1u;
}

static inline void draw_sync(void) {
  dma2_wait();
  gpu_wait_idle();
}

/* Linked list of GP0 packets (ordering table entries are list nodes with no words). */
static inline void send_list(const u32 *head) {
  dma2_wait();
  gpu_wait_dma();
  GP1 = 0x04000002; /* DMA direction CPU -> GP0 */
  D2_MADR = (u32)head & 0xFFFFFF;
  D2_BCR = 0;
  D2_CHCR = 0x01000401;
}

/* CPU -> VRAM copy of w x h 16-bit pixels at (x, y) by a DMA block transfer (w*h even). */
static inline void load_image(int x, int y, int w, int h, const void *data) {
  u32 cmd[3] = {0xA0000000u, ((u32)y << 16) | (u32)x, ((u32)h << 16) | (u32)w};
  dma2_wait();
  gp0_words(cmd, 3);
  u32 words = (u32)(w * h + 1) / 2;
  u32 bs = 16;
  while (words % bs) bs >>= 1;
  gpu_wait_dma();
  GP1 = 0x04000002;
  D2_MADR = (u32)data & 0xFFFFFF;
  D2_BCR = ((words / bs) << 16) | bs;
  D2_CHCR = 0x01000201;
  dma2_wait();
  gp0_1(0x01000000); /* clear the texture cache, as games do after an upload */
}

static inline u32 xy(int x, int y) { return ((u32)(y & 0xFFFF) << 16) | (u32)(x & 0xFFFF); }
static inline u32 rgb(int r, int g, int b) { return ((u32)b << 16) | ((u32)g << 8) | (u32)r; }
static inline u32 tpage(int x, int y, int depth, int abr) {
  return (u32)((x / 64) | ((y / 256) << 4) | (abr << 5) | (depth << 7));
}
static inline u32 clut(int x, int y) { return (u32)((y << 6) | (x >> 4)); }

/* Display setup: hres 0..3 (256/320/512/640), interlaced 480 lines, 24-bit. */
static void display_init(int hres, int interlace480, int bpp24) {
  GP1 = 0x00000000;
  GP1 = 0x08000000u | (u32)hres | (interlace480 ? 0x24u : 0u) | (bpp24 ? 0x10u : 0u);
  GP1 = 0x06C60260; /* horizontal display range (2560 GPU clocks) */
  GP1 = 0x07040010; /* vertical display range: 240 lines per field */
  GP1 = 0x05000000;
  GP1 = 0x03000000; /* display on */
  DPCR |= 0x800;    /* DMA channel 2 on */
  I_MASK = 0;
}

static inline void display_at(int x, int y) { GP1 = 0x05000000u | ((u32)y << 10) | (u32)x; }

/* Drawing environment: area, offset, draw-to-display allowed, dithering. */
static void draw_env(int x, int y, int w, int h, int dither) {
  u32 c[4] = {
      0xE1000400u | (dither ? 0x200u : 0u),
      0xE3000000u | ((u32)y << 10) | (u32)x,
      0xE4000000u | ((u32)(y + h - 1) << 10) | (u32)(x + w - 1),
      0xE5000000u | (((u32)y & 0x7FF) << 11) | ((u32)x & 0x7FF),
  };
  gp0_words(c, 4);
}

static void fill_rect(int x, int y, int w, int h, u32 color) {
  u32 c[3] = {0x02000000u | color, xy(x, y), xy(w, h)};
  gp0_words(c, 3);
}

/* Packet buffer and ordering table (reverse-linked, entry 0 last, as ClearOTagR builds it). */
#define OT_LEN 256
#define PKT_WORDS (96 * 1024)
extern u32 g_ot[OT_LEN];
extern u32 g_pkt[PKT_WORDS];
extern u32 g_pkt_used;

static void ot_clear(void) {
  g_ot[0] = 0x00FFFFFF;
  for (int i = 1; i < OT_LEN; i++) g_ot[i] = (u32)&g_ot[i - 1] & 0xFFFFFF;
  g_pkt_used = 0;
}

/* Allocates a primitive of n command words linked at depth z (0 = drawn last). */
static inline u32 *prim(int z, int n) {
  if (z < 0) z = 0;
  if (z >= OT_LEN) z = OT_LEN - 1;
  u32 *p = &g_pkt[g_pkt_used];
  g_pkt_used += (u32)n + 1;
  p[0] = ((u32)n << 24) | (g_ot[z] & 0xFFFFFF);
  g_ot[z] = (g_ot[z] & 0xFF000000u) | ((u32)p & 0xFFFFFF);
  return p + 1;
}

static inline void ot_draw(void) { send_list(&g_ot[OT_LEN - 1]); }

/* Integer sine (Q12, 4096 = 1.0) over 1024 steps per turn, built without floating point. */
extern s16 g_sin[1024];
static void sin_init(void) {
  /* Rotation by 2*pi/1024 in Q30 (cos 0.99998117528, sin 0.00613588465). */
  s32 c = 4096 << 16, s = 0;
  const s32 kc = 65535, ks = 402; /* Q16 */
  for (int i = 0; i < 1024; i++) {
    g_sin[i] = (s16)((s + (1 << 15)) >> 16);
    s32 nc = (s32)(((long long)c * kc - (long long)s * ks) >> 16);
    s32 ns = (s32)(((long long)s * kc + (long long)c * ks) >> 16);
    c = nc;
    s = ns;
  }
}
static inline s32 isin(int a) { return g_sin[a & 1023]; }
static inline s32 icos(int a) { return g_sin[(a + 256) & 1023]; }

#endif
