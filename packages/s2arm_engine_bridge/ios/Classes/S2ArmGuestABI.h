#pragma once
// The engine's guest interface as this host calls it. S2ArmEngine.framework is opened with dlopen and never linked, so its
// public header (runtime/src/rb_guest.h of patch 0003, copied into S2ArmEngine.framework/Headers) is not on this pod's
// search path: the declarations below copy it field for field. test/s2arm_engine_bridge_test.py compares this struct with
// the one in build-utils/s2arm/engine/patches/0003-guest-configure-launch-context-and-window.patch, as patch 0010 extends it
// (session_parked, parked_context), and fails on any change.
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct s2a_rb_guest_config {
    uint32_t size;
    const char *game_id;
    const char *images;
    const char *module_dir;
    const char *caps_dir;
    const char *game_data;
    const char *ryu_data;
    const char *docs;
    void *(*prepare_code)(void *address, size_t length, void *context);
    void *prepare_context;
    void (*session_ended)(int code, const char *reason, void *context);
    void *ended_context;
    void (*session_parked)(const char *reason, void *context);   // patch 0010: Quit parked the session (same game can resume)
    void *parked_context;
} s2a_rb_guest_config;

// Looked up with dlsym after the dlopen (names of rb_guest.h).
typedef int (*s2a_rb_guest_configure_fn)(const s2a_rb_guest_config *config, char *error, size_t error_size);
typedef void *(*s2a_rb_guest_make_view_controller_fn)(void);   // UIViewController *, autoreleased (main thread)
typedef int (*s2a_rb_guest_start_fn)(char *error, size_t error_size);
typedef void (*s2a_rb_guest_stop_fn)(const char *reason);
typedef int (*s2a_rb_guest_parked_fn)(void);                        // patch 0010
typedef void *(*s2a_rb_guest_view_controller_fn)(void);             // patch 0010: the parked game's view controller (main thread)
typedef int (*s2a_rb_guest_resume_fn)(char *error, size_t error_size);   // patch 0010 (main thread, view in a window)
typedef int (*s2a_rb_guest_set_fps_limit_fn)(int fps);   // patch 0078: 0 or 24–1000; 0 = in effect from the next frame, -1 refused, -2 off
typedef int (*s2a_rb_guest_benchmark_fn)(int command, const char *metadata_json, char *out, size_t cap); // patch 0171, optional
// patch 0345/0421/0856: 0 off, 1 classic (30 fps games), 2 adaptive (all games); 0 = in effect from the next frame (0856+: can
// also arm live in a session started with S2A_RB_FI=0 on Metal 4), -1 not active in older engines, -2 device/backend cannot interpolate
typedef int (*s2a_rb_guest_set_frame_interp_fn)(int on);
// patch 0419: 1 fluid (non-blocking render pipelines), 0 strict (synchronous wait); 0 = in effect from the next frame
typedef int (*s2a_rb_guest_set_fluid_pso_fn)(int on);
// engine rb_fg_host.inc (frame generation, round 2 / 0856): the display rate during play, 0 Automatic, 1 60 Hz, 2 120 Hz; 0 = taken from now on,
// -1 = this session does not follow it (frame generation not on, or the rules of before): S2A_RB_DISPLAY_RATE at the next start
typedef int (*s2a_rb_guest_set_display_rate_fn)(int mode);
// engine rb_fg_host.inc (S2Arm patch 0856): read-only live status JSON of frame generation for the in-game menu (non-blocking, zero GPU calls).
// Returns 0 on success, -1 on invalid/small buffer.
typedef int (*s2a_rb_guest_fg_status_fn)(char *out, size_t cap);
// patch 0457: read-only live telemetry JSON for unified RBPerformanceHudView (non-blocking, zero GPU calls).
typedef int (*s2a_rb_guest_perf_stats_fn)(char *out, size_t cap);
// patch 0494: pause (1) or resume (0) guest execution, GPU, and controller input while RewindBox's in-game menu is open.
typedef int (*s2a_rb_guest_set_paused_fn)(int paused);

#define S2A_RB_GUEST_CONFIGURE "s2a_rb_guest_configure"
#define S2A_RB_GUEST_MAKE_VIEW_CONTROLLER "s2a_rb_guest_make_view_controller"
#define S2A_RB_GUEST_START "s2a_rb_guest_start"
#define S2A_RB_GUEST_STOP "s2a_rb_guest_stop"
#define S2A_RB_GUEST_PARKED "s2a_rb_guest_parked"
#define S2A_RB_GUEST_VIEW_CONTROLLER "s2a_rb_guest_view_controller"
// Optional extension. The configuration struct and legacy entry points are unchanged.
typedef int (*s2a_rb_stage_title_fn)(const s2a_rb_guest_config *, char *, size_t);
#define S2A_RB_GUEST_STAGE_TITLE "s2a_rb_guest_stage_title"
#define S2A_RB_GUEST_RESUME "s2a_rb_guest_resume"
#define S2A_RB_GUEST_SET_FPS_LIMIT "s2a_rb_guest_set_fps_limit"   // patch 0078: absent in engines before it
#define S2A_RB_GUEST_BENCHMARK "s2a_rb_guest_benchmark"           // patch 0171: status/start/end/invalidate
#define S2A_RB_GUEST_SET_FRAME_INTERP "s2a_rb_guest_set_frame_interp"   // patch 0345/0421/0856: absent in engines before it
#define S2A_RB_GUEST_SET_FLUID_PSO "s2a_rb_guest_set_fluid_pso"         // patch 0419: absent in engines before it
#define S2A_RB_GUEST_SET_DISPLAY_RATE "s2a_rb_guest_set_display_rate"   // engine rb_fg_host.inc: absent in engines before it
#define S2A_RB_GUEST_FG_STATUS "s2a_rb_guest_fg_status"                 // engine rb_fg_host.inc (0856): absent in engines before it
#define S2A_RB_GUEST_PERF_STATS "s2a_rb_guest_perf_stats"               // patch 0457: absent in engines before it
#define S2A_RB_GUEST_SET_PAUSED "s2a_rb_guest_set_paused"               // patch 0494: absent in engines before it

// The title profile is processed on the host work queue before game start. GPU
// status comes from strict probes in the game's own NVN renderer.
typedef int (*s2arm_graphics_inflate_fn)(const void *, size_t, void **, size_t *, size_t);
typedef int (*s2arm_graphics_spill_fn)(const void *, size_t, int, uint64_t, int (*)(void *), void *, uint64_t *);
typedef int (*s2arm_graphics_prepare_fn)(const char *gid, const char *build_id, const char *game_data,
    const char *wire, int (*cancel)(void *), void *context, uint64_t stats[8], s2arm_graphics_inflate_fn inflate,
    void (*progress)(void *, uint64_t, uint64_t), s2arm_graphics_spill_fn spill);
typedef int (*s2arm_graphics_status_fn)(uint64_t stats[6]);
#define S2ARM_GRAPHICS_PREPARE "s2a_rb_guest_prepare_graphics"
#define S2ARM_GRAPHICS_STATUS "s2a_rb_guest_prepare_gpu_status"
typedef int (*s2arm_catalog_sync_fn)(const char *gid, const char *game_data, const char *wire,
    int (*cancel)(void *), void *context, uint64_t stats[8], s2arm_graphics_inflate_fn inflate,
    void (*progress)(void *, uint64_t, uint64_t), s2arm_graphics_spill_fn spill);
#define S2ARM_CATALOG_SYNC "s2a_rb_guest_sync_catalog"

// session_ended codes (rb_guest.h): 0 normal end, 1 the session could not start, 86 watchdog or GPU stop,
// 134 fatal engine error (the process aborts after the call).
enum { S2A_RB_ENDED_NORMAL = 0, S2A_RB_ENDED_START_FAILED = 1, S2A_RB_ENDED_WATCHDOG = 86, S2A_RB_ENDED_FATAL = 134 };

#ifdef __cplusplus
}
#endif
