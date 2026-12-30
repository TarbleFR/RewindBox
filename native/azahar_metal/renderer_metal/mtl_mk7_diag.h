// Copyright 2026 RewindBox / Azahar Emulator Project
// Licensed under GPLv3 or any later version.
//
// Temporary 1-shot Metal 4 frame profiler ([rb-metal-mk7prof]) for attributing the
// Mario Kart 7 menu GPU wall (#00, #02, Wheels->Glider jump, memless=0, #01/#03 blits).
// Pure POD + std::string (zero ObjC/Surface* pointers) so async Metal 4 feedback handlers
// can emit safely without retaining textures or touching rasterizer state.
// Remove after capturing and closing the attributed root causes.

#pragma once

#include <algorithm>
#include <array>
#include <cstdio>
#include <mutex>
#include <string>
#include <vector>

#include "common/common_types.h"
#include "video_core/renderer_metal/mtl_instance.h"

namespace Metal {

struct Mk7DiagTexInfo {
    bool valid{false};
    u32 tex_w{0};
    u32 tex_h{0};
    u32 pica_w{0};
    u32 pica_h{0};
    u32 scale{0};
    u32 mtl_fmt{0};
    u32 pica_fmt{0};
    u32 mips{0};
    u32 addr{0};
    bool is_rt{false};
    u8 min_f{0};
    u8 mag_f{0};
    u8 mip_f{0};
    u8 ws{0};
    u8 wt{0};
};

struct Mk7DiagShaderGroup {
    u64 fs_hash{0};
    u64 blend_key{0};
    u64 tex0_key{0};
    u32 draws{0};
    u32 acc_draws{0};
    u32 verts{0};
    u32 vtx_draws{0};
    double sc_mpx{0.0};
    double vtx_mpx{0.0};
    u8 bl_en{0};
    u8 bl_eq{0};
    u8 bl_src{0};
    u8 bl_dst{0};
    u8 lop{0};
    u8 cmask{0};
    u8 dt{0};
    u8 dw{0};
    u8 at{0};
    u8 fog{0};
    u8 lit{0};
    u8 pt{0};
    u8 fbf{0};
    u8 used_tex_mask{0};
    u8 pa_min{255};
    u8 pa_max{0};
    bool pa_valid{false};
    std::array<Mk7DiagTexInfo, 3> tex{};
};

struct Mk7DiagFirstDraw {
    u32 draw_idx{0};
    bool acc{false};
    bool idx{false};
    u8 topo{0};
    u32 nv{0};
    std::array<u32, 4> sc{};
    std::array<s32, 4> vp{};
    u32 cw{0};
    u32 ch{0};
    u32 req_w{0};
    u32 req_h{0};
    u8 bl_en{0};
    u8 bl_eq{0};
    u8 bl_src{0};
    u8 bl_dst{0};
    u8 lop{0};
    u8 cmask{0};
    u8 dt{0};
    u8 dw{0};
    u8 dcmp{0};
    u8 st_en{0};
    u8 st_cmp{0};
    u8 st_pass{0};
    u8 st_wmask{0};
    u8 at_en{0};
    u8 at_func{0};
    u8 at_ref{0};
    u8 aa{0};
    u8 fog{0};
    u8 texm{0};
    u64 fs_hash{0};
    u8 c_pds{0};
    bool c_pc{false};
    bool d_pc{false};
    bool discard_c{false};
    bool discard_d{false};
    bool pure_cand{false};
    bool cov_ok{false};
    std::string cov_fail;
    bool has_pts{false};
    std::array<f32, 8> pts{};
    f32 z_lo{0.0f};
    f32 z_hi{0.0f};
};

struct Mk7DiagBlitMeta {
    bool valid{false};
    u32 src_addr{0};
    u32 dst_addr{0};
    u32 src_w{0};
    u32 src_h{0};
    u32 dst_w{0};
    u32 dst_h{0};
    u32 src_scale{0};
    u32 dst_scale{0};
    u32 src_pf{0};
    u32 dst_pf{0};
    std::array<u32, 4> srect{};
    std::array<u32, 4> drect{};
    u8 pds{0};
    bool linear{false};
    u32 box_flags{0};
    std::string t2skip;
};

struct Mk7DiagOp {
    enum class Kind : u8 { Pass, Blit };
    Kind kind{Kind::Pass};
    u32 w{0};
    u32 h{0};
    u32 full_w{0};
    u32 full_h{0};
    u32 color_fmt{0};
    u32 depth_fmt{0};
    u32 color_addr{0};
    u32 depth_addr{0};
    char la[4]{'-', '-', '-', '\0'};
    char sa[4]{'-', '-', '-', '\0'};
    bool trimmed{false};
    bool fcdc{false};
    u8 ent_bar_kind{0};
    u32 mid_barriers{0};
    u32 draws{0};
    u32 verts{0};
    u32 lit{0};
    u32 fog{0};
    u32 pt{0};
    u32 at{0};
    u32 bl{0};
    u32 fbf{0};
    u32 dw{0};
    u32 vtx_draws{0};
    double sc_mpx{0.0};
    double vtx_mpx{0.0};
    double gpu_start_s{0.0};
    double gpu_end_s{0.0};
    bool has_gpu_time{false};
    Mk7DiagBlitMeta blit{};
    std::vector<Mk7DiagShaderGroup> shaders;
    std::vector<Mk7DiagFirstDraw> first_draws;
};

struct Mk7DiagCapture {
    std::mutex mutex;
    std::string bucket;
    u64 frame{0};
    double ema_g3_ms{0.0};
    double ema_gfi_ms{0.0};
    bool isolate_flushes{false};
    u32 clears{0};
    u32 copies{0};
    u32 blits{0};
    u32 uploads{0};
    u32 prepass_uploads{0};
    u32 ent_barriers{0};
    u32 mid_barriers{0};
    std::vector<Mk7DiagOp> ops;
    std::vector<std::string> events;
    std::vector<std::string> msl_lines;
    Mk7DiagBlitMeta pending_blit{};
    int active_pass_op{-1};
    u32 pending_cbs{0};
    bool frame_ended{false};
    bool emitted{false};
};

inline void EmitMk7DiagReport(const Instance& instance, const Mk7DiagCapture& cap) {
    double base_t = 0.0;
    double max_t = 0.0;
    double iso_sum = 0.0;
    bool have_any_time = false;
    for (const auto& op : cap.ops) {
        if (!op.has_gpu_time || op.gpu_end_s <= op.gpu_start_s || op.gpu_start_s <= 0.0) {
            continue;
        }
        const double dur_ms = (op.gpu_end_s - op.gpu_start_s) * 1000.0;
        iso_sum += dur_ms;
        if (!have_any_time) {
            base_t = op.gpu_start_s;
            max_t = op.gpu_end_s;
            have_any_time = true;
        } else {
            base_t = std::min(base_t, op.gpu_start_s);
            max_t = std::max(max_t, op.gpu_end_s);
        }
    }
    const double iso_wall = have_any_time ? (max_t - base_t) * 1000.0 : 0.0;

    char buf[1024];
    std::snprintf(buf, sizeof(buf),
                  "bucket=%s f=%llu ema_g3=%.2f ema_gfi=%.2f iso=%d ops=%zu "
                  "iso_sum=%.3f iso_wall=%.3f clr=%u copy=%u blit=%u up=%u ppup=%u "
                  "ebar=%u mbar=%u",
                  cap.bucket.c_str(), static_cast<unsigned long long>(cap.frame), cap.ema_g3_ms,
                  cap.ema_gfi_ms, cap.isolate_flushes ? 1 : 0, cap.ops.size(), iso_sum, iso_wall,
                  cap.clears, cap.copies, cap.blits, cap.uploads, cap.prepass_uploads,
                  cap.ent_barriers, cap.mid_barriers);
    instance.EmitDiagnostic("rb-metal-mk7prof", buf);

    for (std::size_t i = 0; i < cap.ops.size(); ++i) {
        const auto& op = cap.ops[i];
        const double dur_ms =
            op.has_gpu_time ? (op.gpu_end_s - op.gpu_start_s) * 1000.0 : -1.0;
        const double rel_s =
            (op.has_gpu_time && have_any_time) ? (op.gpu_start_s - base_t) * 1000.0 : -1.0;
        const double rel_e =
            (op.has_gpu_time && have_any_time) ? (op.gpu_end_s - base_t) * 1000.0 : -1.0;
        if (op.kind == Mk7DiagOp::Kind::Pass) {
            std::snprintf(
                buf, sizeof(buf),
                "#%02zu pass %ux%u(%ux%u) fmt=%u/%u c=0x%x d=0x%x la=%s sa=%s trim=%d fcdc=%d "
                "ms=%.3f[%.3f..%.3f] d=%u v=%u lit=%u fog=%u pt=%u at=%u bl=%u fbf=%u dw=%u "
                "sc_mpx=%.2f vtx_mpx=%.2f(%u/%u) ebar=%u mbar=%u",
                i, op.w, op.h, op.full_w, op.full_h, op.color_fmt, op.depth_fmt, op.color_addr,
                op.depth_addr, op.la, op.sa, op.trimmed ? 1 : 0, op.fcdc ? 1 : 0, dur_ms, rel_s,
                rel_e, op.draws, op.verts, op.lit, op.fog, op.pt, op.at, op.bl, op.fbf, op.dw,
                op.sc_mpx, op.vtx_mpx, op.vtx_draws, op.draws, static_cast<unsigned>(op.ent_bar_kind),
                op.mid_barriers);
            instance.EmitDiagnostic("rb-metal-mk7op", buf);

            std::vector<std::size_t> order(op.shaders.size());
            for (std::size_t k = 0; k < order.size(); ++k) {
                order[k] = k;
            }
            std::sort(order.begin(), order.end(), [&](std::size_t a, std::size_t b) {
                const auto& sa = op.shaders[a];
                const auto& sb = op.shaders[b];
                if (sa.vtx_mpx != sb.vtx_mpx) return sa.vtx_mpx > sb.vtx_mpx;
                if (sa.sc_mpx != sb.sc_mpx) return sa.sc_mpx > sb.sc_mpx;
                return sa.draws > sb.draws;
            });
            const std::size_t limit = std::min<std::size_t>(order.size(), 6u);
            for (std::size_t k = 0; k < limit; ++k) {
                const auto& sh = op.shaders[order[k]];
                std::string line;
                line.reserve(512);
                char hdr[320];
                std::snprintf(
                    hdr, sizeof(hdr),
                    "#%02zu sh=%016llx d=%u v=%u acc=%u vtx_mpx=%.2f(%u) sc_mpx=%.2f "
                    "bl=%u(%u:%u,%u) lop=%u cm=0x%x dt=%u dw=%u at=%u fog=%u lit=%u pt=%u fbf=%u "
                    "m=0x%x",
                    i, static_cast<unsigned long long>(sh.fs_hash), sh.draws, sh.verts,
                    sh.acc_draws, sh.vtx_mpx, sh.vtx_draws, sh.sc_mpx,
                    static_cast<unsigned>(sh.bl_en), static_cast<unsigned>(sh.bl_eq),
                    static_cast<unsigned>(sh.bl_src), static_cast<unsigned>(sh.bl_dst),
                    static_cast<unsigned>(sh.lop), static_cast<unsigned>(sh.cmask),
                    static_cast<unsigned>(sh.dt), static_cast<unsigned>(sh.dw),
                    static_cast<unsigned>(sh.at), static_cast<unsigned>(sh.fog),
                    static_cast<unsigned>(sh.lit), static_cast<unsigned>(sh.pt),
                    static_cast<unsigned>(sh.fbf), static_cast<unsigned>(sh.used_tex_mask));
                line += hdr;
                if (sh.pa_valid) {
                    char pa[48];
                    std::snprintf(pa, sizeof(pa), " pa=%u..%u",
                                  static_cast<unsigned>(sh.pa_min),
                                  static_cast<unsigned>(sh.pa_max));
                    line += pa;
                }
                for (u32 u = 0; u < 3u; ++u) {
                    const auto& t = sh.tex[u];
                    if (!t.valid) continue;
                    char tb[160];
                    std::snprintf(
                        tb, sizeof(tb),
                        " t%u=%ux%u(p%ux%u,s%u,f%u,pf%u,m%u,rt%d,a=0x%x,smp=%u/%u/%u:%u/%u)",
                        u, t.tex_w, t.tex_h, t.pica_w, t.pica_h, t.scale, t.mtl_fmt, t.pica_fmt,
                        t.mips, t.is_rt ? 1 : 0, t.addr, static_cast<unsigned>(t.min_f),
                        static_cast<unsigned>(t.mag_f), static_cast<unsigned>(t.mip_f),
                        static_cast<unsigned>(t.ws), static_cast<unsigned>(t.wt));
                    line += tb;
                }
                instance.EmitDiagnostic("rb-metal-mk7sh", line);
            }

            for (const auto& fd : op.first_draws) {
                char dbuf[768];
                int n = std::snprintf(
                    dbuf, sizeof(dbuf),
                    "#%02zu d%u acc=%d idx=%d topo=%u nv=%u sh=%016llx "
                    "sc=%u,%u,%u,%u vp=%d,%d,%d,%d c=%ux%u req=%ux%u "
                    "bl=%u(%u:%u,%u) lop=%u cm=0x%x dt=%u dw=%u dc=%u "
                    "st=%u(%u,%u,0x%x) at=%u(%u,%u) aa=%u fog=%u m=0x%x "
                    "pds=%u cpc=%d dpc=%d dis=%d/%d pure=%d cov=%d(%s)",
                    i, fd.draw_idx, fd.acc ? 1 : 0, fd.idx ? 1 : 0,
                    static_cast<unsigned>(fd.topo), fd.nv,
                    static_cast<unsigned long long>(fd.fs_hash),
                    fd.sc[0], fd.sc[1], fd.sc[2], fd.sc[3],
                    fd.vp[0], fd.vp[1], fd.vp[2], fd.vp[3],
                    fd.cw, fd.ch, fd.req_w, fd.req_h,
                    static_cast<unsigned>(fd.bl_en), static_cast<unsigned>(fd.bl_eq),
                    static_cast<unsigned>(fd.bl_src), static_cast<unsigned>(fd.bl_dst),
                    static_cast<unsigned>(fd.lop), static_cast<unsigned>(fd.cmask),
                    static_cast<unsigned>(fd.dt), static_cast<unsigned>(fd.dw),
                    static_cast<unsigned>(fd.dcmp),
                    static_cast<unsigned>(fd.st_en), static_cast<unsigned>(fd.st_cmp),
                    static_cast<unsigned>(fd.st_pass), static_cast<unsigned>(fd.st_wmask),
                    static_cast<unsigned>(fd.at_en), static_cast<unsigned>(fd.at_func),
                    static_cast<unsigned>(fd.at_ref), static_cast<unsigned>(fd.aa),
                    static_cast<unsigned>(fd.fog), static_cast<unsigned>(fd.texm),
                    static_cast<unsigned>(fd.c_pds), fd.c_pc ? 1 : 0, fd.d_pc ? 1 : 0,
                    fd.discard_c ? 1 : 0, fd.discard_d ? 1 : 0, fd.pure_cand ? 1 : 0,
                    fd.cov_ok ? 1 : 0, fd.cov_fail.empty() ? "-" : fd.cov_fail.c_str());
                if (fd.has_pts && n > 0 && static_cast<std::size_t>(n) < sizeof(dbuf)) {
                    std::snprintf(
                        dbuf + n, sizeof(dbuf) - static_cast<std::size_t>(n),
                        " pts=(%.0f,%.0f)(%.0f,%.0f)(%.0f,%.0f)(%.0f,%.0f) z=%.3f..%.3f",
                        fd.pts[0], fd.pts[1], fd.pts[2], fd.pts[3],
                        fd.pts[4], fd.pts[5], fd.pts[6], fd.pts[7], fd.z_lo, fd.z_hi);
                }
                instance.EmitDiagnostic("rb-metal-mk7d0", dbuf);
            }
        } else {
            const auto& bm = op.blit;
            std::snprintf(
                buf, sizeof(buf),
                "#%02zu blit %ux%u->%ux%u fmt=%u->%u la=%s sa=%s ms=%.3f[%.3f..%.3f] "
                "ebar=%u src=0x%x(%ux%u,s%u,pf%u) dst=0x%x(%ux%u,s%u,pf%u) "
                "sr=%u,%u,%u,%u dr=%u,%u,%u,%u pds=%u lin=%d box=0x%x t2skip=%s",
                i, op.full_w, op.full_h, op.w, op.h, op.depth_fmt, op.color_fmt, op.la, op.sa,
                dur_ms, rel_s, rel_e, static_cast<unsigned>(op.ent_bar_kind),
                bm.src_addr, bm.src_w, bm.src_h, bm.src_scale, bm.src_pf,
                bm.dst_addr, bm.dst_w, bm.dst_h, bm.dst_scale, bm.dst_pf,
                bm.srect[0], bm.srect[1], bm.srect[2], bm.srect[3],
                bm.drect[0], bm.drect[1], bm.drect[2], bm.drect[3],
                static_cast<unsigned>(bm.pds), bm.linear ? 1 : 0, bm.box_flags,
                bm.t2skip.empty() ? "direct" : bm.t2skip.c_str());
            instance.EmitDiagnostic("rb-metal-mk7op", buf);
        }
    }

    const std::size_t ev_limit = std::min<std::size_t>(cap.events.size(), 8u);
    for (std::size_t i = 0; i < ev_limit; ++i) {
        instance.EmitDiagnostic("rb-metal-mk7ev", cap.events[i]);
    }
    for (const auto& ml : cap.msl_lines) {
        instance.EmitDiagnostic("rb-metal-mk7msl", ml);
    }
}

} // namespace Metal
