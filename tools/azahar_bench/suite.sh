#!/bin/bash
# suite.sh CORE RUNDIR HBDIR: the fixed workload set. HBDIR holds rbstress/, rbstress_mk7c/,
# rbstress_mk7d/ (MK7's one-surface layout), rbstress_mk7e/ and rbstress_mk7f/ (its second pass still open when
# the frame ends, then left or resumed by the next frame), rbstress_decal/ (custom depth maps whose result is
# visible: decals biased toward the camera, fog, clipping planes crossed, depths clamped), rbstress_hazards/ (texture paths of the pass prologue and of
# descriptor reuse), rbstress_cover/ and rbstress_cover_vs/ (passes that drop the loads their first draw
# replaces, real and virtual stencil planes; adversarial under RBH_POISON=1) and the citro3d examples built with devkitARM (examples/3ds/graphics/gpu/*). Compare two run dirs with
# report.py (fidelity: every image of every deterministic workload; work: windows aligned on content).
D=$(dirname "$0"); CORE=$1; R=$2; HB=$3; mkdir -p "$R"
one() { "$D/run_one.sh" "$CORE" "$@"; }
one $HB/rbstress/rbstress.3dsx 1 92 30 $R/rbstress-x1 --dump 89
one $HB/rbstress/rbstress.3dsx 10 38 24 $R/rbstress-x10 --dump 35
one $HB/rbstress/rbstress.3dsx 8 38 24 $R/rbstress-x8
one $HB/rbstress/rbstress.3dsx 9 38 24 $R/rbstress-x9
one $HB/rbstress_mk7c/rbstress_mk7c.3dsx 1 92 30 $R/mk7c-x1 --dump 89
one $HB/rbstress_mk7c/rbstress_mk7c.3dsx 10 38 24 $R/mk7c-x10
one $HB/rbstress_mk7d/rbstress_mk7d.3dsx 1 92 30 $R/mk7d-x1 --dump 89
one $HB/rbstress_mk7d/rbstress_mk7d.3dsx 10 38 24 $R/mk7d-x10
one $HB/rbstress_mk7e/rbstress_mk7e.3dsx 1 92 30 $R/mk7e-x1 --dump 89
one $HB/rbstress_mk7e/rbstress_mk7e.3dsx 10 38 24 $R/mk7e-x10
one $HB/rbstress_mk7f/rbstress_mk7f.3dsx 1 92 30 $R/mk7f-x1 --dump 89
one $HB/rbstress_mk7f/rbstress_mk7f.3dsx 10 38 24 $R/mk7f-x10 --dump 35
one $HB/rbstress_decal/rbstress_decal.3dsx 1 92 30 $R/decal-x1 --dump 89
one $HB/rbstress_decal/rbstress_decal.3dsx 10 38 24 $R/decal-x10 --dump 35
one $HB/rbstress_hazards/rbstress_hazards.3dsx 1 92 30 $R/hazards-x1 --dump 89
# Passes that do not load what their first draw replaces (eighth series): compare under RBH_POISON=1.
one $HB/rbstress_cover/rbstress_cover.3dsx 1 92 30 $R/cover-x1 --dump 89
one $HB/rbstress_cover/rbstress_cover.3dsx 8 38 24 $R/cover-x8
one $HB/rbstress_cover_vs/rbstress_cover_vs.3dsx 1 92 30 $R/cover_vs-x1 --dump 89
one $HB/rbstress_cover_vs/rbstress_cover_vs.3dsx 8 38 24 $R/cover_vs-x8
for e in lenny textured_cube fragment_light toon_shading mipmap_fog particles proctex both_screens gpusprites cubemap normal_mapping composite_scene loop_subdivision geoshader immediate simple_tri 2d_shapes stereoscopic_2d wide_mode_3d multiple_buf; do
  one $HB/$e/$e.3dsx 1 62 30 $R/$e-x1
done
for e in lenny fragment_light toon_shading particles composite_scene; do one $HB/$e/$e.3dsx 8 26 16 $R/$e-x8; done
