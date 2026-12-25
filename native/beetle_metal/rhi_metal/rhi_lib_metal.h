// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Native Apple Metal 4 RHI interface for BeetleMetalCore (with Metal 3 fallback on iOS < 26).
// Plugs directly into Beetle PSX's rhi_intf.c with ZERO Vulkan, MoltenVK, or OpenGL.

#ifndef BEETLE_METAL_RHI_LIB_METAL_H
#define BEETLE_METAL_RHI_LIB_METAL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#include "libretro.h"
#include "BeetleMetalCoreABI.h"

#ifdef __cplusplus
extern "C" {
#endif

// Standard Beetle PSX RHI backend hooks (called from rhi/rhi_intf.c when HAVE_METAL=1)
bool rhi_metal_open(bool is_pal);
void rhi_metal_close(void);
void rhi_metal_refresh_variables(void);
void rhi_metal_prepare_frame(void);
void rhi_metal_finalize_frame(const void* fb, unsigned width, unsigned height, unsigned pitch);
void rhi_metal_get_system_av_info(struct retro_system_av_info* info);

void rhi_metal_set_tex_window(uint8_t tww, uint8_t twh, uint8_t twx, uint8_t twy);
void rhi_metal_set_mask_setting(uint32_t mask_set_or, uint32_t mask_eval_and);
void rhi_metal_invalidate_clut_cache(void);
void rhi_metal_set_draw_offset(int16_t x, int16_t y);
void rhi_metal_set_draw_area(uint16_t x0, uint16_t y0, uint16_t x1, uint16_t y1);
void rhi_metal_set_vram_framebuffer_coords(uint32_t xstart, uint32_t ystart);
void rhi_metal_set_horizontal_display_range(uint16_t x1, uint16_t x2);
void rhi_metal_set_vertical_display_range(uint16_t y1, uint16_t y2);
void rhi_metal_set_display_mode(bool depth_24bpp, bool is_pal, bool is_480i, int width_mode);
void rhi_metal_toggle_display(bool status);

void rhi_metal_push_triangle(
    float p0x, float p0y, float p0w,
    float p1x, float p1y, float p1w,
    float p2x, float p2y, float p2w,
    uint32_t c0, uint32_t c1, uint32_t c2,
    const float* precise_rgb,
    const float* fog,
    uint16_t t0x, uint16_t t0y,
    uint16_t t1x, uint16_t t1y,
    uint16_t t2x, uint16_t t2y,
    uint16_t min_u, uint16_t min_v,
    uint16_t max_u, uint16_t max_v,
    uint16_t texpage_x, uint16_t texpage_y,
    uint16_t clut_x, uint16_t clut_y,
    uint8_t texture_blend_mode,
    uint8_t depth_shift,
    bool dither,
    int blend_mode,
    bool mask_test,
    bool set_mask);

void rhi_metal_push_quad(
    float p0x, float p0y, float p0w,
    float p1x, float p1y, float p1w,
    float p2x, float p2y, float p2w,
    float p3x, float p3y, float p3w,
    uint32_t c0, uint32_t c1, uint32_t c2, uint32_t c3,
    const float* precise_rgb,
    const float* fog,
    uint16_t t0x, uint16_t t0y,
    uint16_t t1x, uint16_t t1y,
    uint16_t t2x, uint16_t t2y,
    uint16_t t3x, uint16_t t3y,
    uint16_t min_u, uint16_t min_v,
    uint16_t max_u, uint16_t max_v,
    uint16_t texpage_x, uint16_t texpage_y,
    uint16_t clut_x, uint16_t clut_y,
    uint8_t texture_blend_mode,
    uint8_t depth_shift,
    bool dither,
    int blend_mode,
    bool mask_test,
    bool set_mask,
    bool is_sprite,
    bool may_be_2d);

void rhi_metal_push_line(
    int16_t p0x, int16_t p0y,
    int16_t p1x, int16_t p1y,
    uint32_t c0, uint32_t c1,
    bool dither,
    int blend_mode,
    bool mask_test,
    bool set_mask);

void rhi_metal_load_image(
    uint16_t x, uint16_t y,
    uint16_t w, uint16_t h,
    uint16_t* vram,
    bool mask_test,
    bool set_mask);

bool rhi_metal_read_vram(uint16_t x, uint16_t y, uint16_t w, uint16_t h, uint16_t* vram);
bool rhi_metal_fbread(uint16_t x, uint16_t y, uint16_t w, uint16_t h, uint16_t* vram);

void rhi_metal_fill_rect(uint32_t color, uint16_t x, uint16_t y, uint16_t w, uint16_t h);
void rhi_metal_copy_rect(
    uint16_t src_x, uint16_t src_y,
    uint16_t dst_x, uint16_t dst_y,
    uint16_t w, uint16_t h,
    bool mask_test, bool set_mask);

// Per-frame CPU/JIT/CD phase statistics passed from BeetleMetalCore.mm
typedef struct RhiMetalHostPhaseStats {
    double   lightrec_ms;
    double   interp_ms;
    double   cd_read_ms;
    uint32_t lightrec_calls;
    uint32_t interp_calls;
    uint32_t interp_fallbacks;
    uint32_t cd_sectors;
    int      jit_status; // 0=interpreter, 1=warmup_interp, 2=lightrec_arm64
    /* TEMP PROBE Seg51 - remove after next capture */
    uint64_t lr_exec_ns;
    uint64_t lr_ev_ns;
    uint32_t lr_exec_calls;
    uint32_t lr_dma_inv_cnt;
    uint64_t lr_dma_inv_bytes;
    uint32_t lr_pgxp_modes;
    uint32_t lr_inv_mode;
    uint64_t lr_code_inv_ns;
    uint32_t lr_code_inv_cnt;
    uint64_t lr_code_inv_bytes;
    uint64_t lr_first_pass_ns;
    uint32_t lr_first_pass_cnt;
    uint32_t lr_precompile_cnt;
    uint32_t lr_emit_cnt;
    uint64_t lr_emit_bytes;
    uint64_t lr_worker_compile_ns;
    uint32_t lr_install_cnt;
    uint32_t lr_rw_cnt;
    uint32_t lr_rw_tag_cnt;
    uint32_t lr_spgp_slow_cnt;
    uint32_t lr_inv_all_cnt;
} RhiMetalHostPhaseStats;

// RewindBox native host bridge hooks (called by BeetleMetalCore.mm)
void rhi_metal_host_set_layer(void* ca_metal_layer, uint32_t width, uint32_t height);
void rhi_metal_host_set_external_layer(void* ca_metal_layer);
void rhi_metal_host_set_cache_dir(const char* cache_dir);
void rhi_metal_host_set_content_paths(const char* saves_dir, const char* rom_path);
void rhi_metal_host_set_log_path(const char* log_path);
void rhi_metal_host_set_session_info(const char* session_id, const char* core_version,
                                     const char* disc_serial, const char* game_title,
                                     uint32_t compat_flags);
void rhi_metal_host_set_controller_summary(const char* p1_summary, const char* p2_summary,
                                           uint32_t total_pad_errors);
void rhi_metal_host_set_slang_hook(NeoBeetleMetalSlangHookFn fn, void* user_data);
void rhi_metal_host_apply_config(const NeoBeetleMetalGraphicsConfig* cfg);
void rhi_metal_host_reload_hd_textures(void);
void rhi_metal_host_notify_memory_pressure(uint32_t level);
void rhi_metal_host_set_paused(int paused);
void rhi_metal_host_present_software_frame(const void* fb, unsigned width, unsigned height, unsigned pitch);
void rhi_metal_host_record_frame_timing(double cpu_ms, double frame_ms, bool jit_active,
                                        uint8_t renderer_mode, double target_fps, bool core_ran);
void rhi_metal_host_record_frame_phases(const RhiMetalHostPhaseStats* phases);
void rhi_metal_host_reset_metrics_window(void);
void rhi_metal_host_get_metrics(NeoBeetleMetalMetrics* out_metrics);
int  rhi_metal_host_capture_screenshot(uint8_t** out_rgba, uint32_t* out_w, uint32_t* out_h);
bool rhi_metal_host_is_metal4_active(void);

#ifdef __cplusplus
}
#endif

#endif // BEETLE_METAL_RHI_LIB_METAL_H
