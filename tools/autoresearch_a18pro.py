#!/usr/bin/env python3
"""RewindBox A18 Pro evidence gate (stdlib only; no FPS projection).

Usage:
  python tools/autoresearch_a18pro.py profile RPCS3
  python tools/autoresearch_a18pro.py compare /local/private/comparison.json
  python tools/autoresearch_a18pro.py selftest

Comparison JSON: schema=1, mode="host"|"device", engine, primary,
pairs=[{"a": run, "b": run}, ...] (>=3 independent matched pairs).
Run: revision, run_id, duration_s, context, metrics, evidence, checks.
metrics: {metric_name: {"value": number, "basis": extraction/method string}}.
evidence: {"path": local relative/absolute file, "sha256": digest,
           "origin": "device_log"|"host_measurement", "extractor": method/range}.
checks: {"correctness": true, "graphics": true, "audio": true,
         "data_integrity": true, "same_work": true, "no_crash": true}
Device runs additionally have ipa; context includes device, soc, ios, title,
version, scene, renderer, resolution, quality, fg, cache, thermal_start,
settings_id, firmware, cpu_mode. Host context includes platform, arch,
compiler, workload_sha256, scene, settings_id; manifest additionally has
device_reference (evidence object of a real device log) and workload (evidence object of the workload derived from that log, origin=device_trace).
For a short non-gameplay task set short_task=true, with a matching scene.
For a sustained device claim set sustained=true; duration >=1800 s.
No private evidence is uploaded. Hashes identify sources but cannot prove
that a human/agent extracted the numeric measurements honestly.
"""
import argparse
import hashlib
import json
import math
from pathlib import Path
from statistics import median
import tempfile

PROFILE = {
    "device": "iPhone 16 Pro Max", "soc": "A18 Pro", "arch": "ARM64",
    "cpu": {"performance_cores": 2, "efficiency_cores": 4},
    "gpu": {"cores": 6, "architecture": "TBDR"},
    "memory": "8 GB shared CPU/GPU physical RAM; available app budget must be measured",
    "display": "ProMotion up to 120 Hz, not an emulation FPS target",
    "frame_budget_ms": {"25": 40, "30": 1000/30, "50": 20, "60": 1000/60, "120": 1000/120},
    "unknown_until_measured": ["sustained clocks", "memory bandwidth", "power ceiling",
                              "iOS app memory limit", "GPU throughput", "thermal endurance"],
    "references": ["https://support.apple.com/en-us/121032",
                   "https://developer.apple.com/documentation/metal/tailor-your-apps-for-apple-gpus-and-tile-based-deferred-rendering"],
}
ENGINES = {
    "RPCS3": "PPU/SPU JIT and reservations, RSX/ZCULL, guest flips, Vulkan/MoltenVK or actual Metal backend",
    "MeloNX": "ARM64 guest execution, NativeAOT/GC, descriptors, Vulkan/MoltenVK, buffer mirrors",
    "S2Arm": "ARM64 runtime/JIT where active, NVN2 Metal 4, PSO, tile loads/stores, UMA, native vs interpolated frames",
    "Azahar": "ARM11 JIT/interpreter, PICA200, actual render scale, shader and texture costs",
    "DeSmuME": "ARM9/ARM7, actual 3D rasterizer and dual-screen cadence, JIT if active",
    "ARMSX2": "EE/VU/GS, PAL/NTSC, blending, JIT and framebuffer transfers",
    "DolphiniOS": "PowerPC JIT, EFB/XFB, shader caches and actual backend",
    "XeniOS": "PowerPC execution, Xenos, actual rendering backend and synchronization",
    "PPSSPP": "MIPS/VFPU, JIT/interpreter, render scale, textures and draw submission",
    "Libretro": "Identify individual core and active backend; separate retro_run, callbacks and presentation",
    "RewindBox": "UI main thread, composition and action-to-usable-state latency; separate engine work",
}
# direction, minimum relative improvement, unit. Counters are real work counters,
# not invented conversion coefficients. A zero baseline is handled explicitly.
DEVICE = {
    "native_fps": (1, .05, "fps"),
    "speed_error_pp": (-1, .05, "percentage points from native speed"),
    "frame_p99_ms": (-1, .10, "ms"),
    "frame_p95_ms": (-1, .10, "ms"),
    "gpu_ms_per_frame": (-1, .05, "ms/native frame"),
    "cpu_ms_per_frame": (-1, .05, "ms/native frame"),
    "energy_mj_per_frame": (-1, .10, "mJ/native frame"),
    "wakeups_per_s": (-1, .15, "wakeups/s"),
    "footprint_mib": (-1, .05, "MiB"),
    "serious_seconds": (-1, .10, "s in Serious or Critical"),
    "stutters_per_min": (-1, .10, "stutters/min"),
    "load_ms": (-1, .05, "ms"),
    "ui_latency_ms": (-1, .05, "ms"),
}
HOST = {
    "elapsed_ns_per_work": (-1, .05, "ns/work unit"),
    "cpu_ns_per_work": (-1, .05, "CPU ns/work unit"),
    "instructions_per_work": (-1, .05, "instructions/work unit"),
    "bytes_copied_per_work": (-1, .05, "bytes/work unit"),
    "allocation_bytes_per_work": (-1, .05, "bytes/work unit"),
    "allocations_per_work": (-1, .05, "allocations/work unit"),
    "wait_ns_per_work": (-1, .05, "ns/work unit"),
    "render_passes_per_work": (-1, .05, "passes/work unit"),
    "compile_ns_per_work": (-1, .05, "ns/work unit"),
    "io_bytes_per_work": (-1, .05, "bytes/work unit"),
}
CHECKS = ("correctness", "graphics", "audio", "data_integrity", "same_work", "no_crash")
DEVICE_CONTEXT = ("device", "soc", "ios", "title", "version", "scene", "renderer",
                  "resolution", "quality", "fg", "cache", "thermal_start", "settings_id",
                  "firmware", "cpu_mode")
HOST_CONTEXT = ("platform", "arch", "compiler", "workload_sha256", "scene", "settings_id")


class Insufficient(ValueError):
    pass


def require(condition, message):
    if not condition:
        raise Insufficient(message)


def string(obj, key):
    value = obj.get(key)
    require(isinstance(value, str) and value.strip() and value.lower() not in ("unknown", "missing", "?"),
            "Missing metadata: " + key)
    return value


def number(value):
    require(type(value) in (float, int) and math.isfinite(value) and value >= 0,
            "Metric/duration must be a nonnegative finite number")
    return float(value)


def evidence(obj, root, origin):
    require(obj.get("origin") == origin, "Wrong evidence origin")
    string(obj, "extractor")
    path = root / string(obj, "path")
    expected = string(obj, "sha256").lower()
    require(len(expected) == 64, "Invalid source hash")
    try:
        with path.open("rb") as f:
            h = hashlib.sha256()
            for chunk in iter(lambda: f.read(1024 * 1024), b""):
                h.update(chunk)
    except OSError as exc:
        raise Insufficient("Source unavailable: " + str(path)) from exc
    require(h.hexdigest() == expected, "Source hash mismatch: " + str(path))
    return expected


def evaluate(doc, root):
    require(doc.get("schema") == 1, "Unsupported schema")
    mode = string(doc, "mode")
    require(mode in ("host", "device"), "Use host or device evidence, not synthetic scores")
    engine = string(doc, "engine")
    primary = string(doc, "primary")
    metrics = DEVICE if mode == "device" else HOST
    require(primary in metrics, "Unsupported primary metric (no synthetic score or extrapolated FPS)")
    pairs = doc.get("pairs")
    require(isinstance(pairs, list) and len(pairs) >= 3, "At least 3 independent matched A/B pairs required")
    context_keys = DEVICE_CONTEXT if mode == "device" else HOST_CONTEXT
    if mode == "host":
        evidence(doc.get("device_reference", {}), root, "device_log")
        workload_hash = evidence(doc.get("workload", {}), root, "device_trace")
    required = {primary}
    if mode == "device":
        required |= ({"ui_latency_ms", "frame_p99_ms", "footprint_mib", "serious_seconds"}
                     if engine == "RewindBox" else
                     {"native_fps", "speed_error_pp", "frame_p99_ms", "footprint_mib", "serious_seconds"})
        if primary in ("energy_mj_per_frame", "serious_seconds") or doc.get("sustained") is True:
            required.add("energy_mj_per_frame")
    ids, hashes, left_ids, right_ids = set(), set(), set(), set()
    a_rows, b_rows, basis = [], [], {}
    fixed_context = None
    for i, pair in enumerate(pairs):
        a, b = pair["a"], pair["b"]
        for side, run in (("A", a), ("B", b)):
            run_id = string(run, "run_id")
            require(run_id not in ids, "Repeated run_id: " + run_id)
            ids.add(run_id)
            rev = string(run, "revision")
            identity = (rev, string(run, "ipa")) if mode == "device" else (rev,)
            (left_ids if side == "A" else right_ids).add(identity)
            dur = number(run["duration_s"])
            require(dur > 0, "Empty run")
            if mode == "device":
                require(dur >= (1800 if doc.get("sustained") is True else 1 if doc.get("short_task") is True else 180),
                        "Device run too short for the stated claim")
            ctx = run["context"]
            for key in context_keys:
                string(ctx, key)
            if mode == "device":
                require(ctx["device"] == PROFILE["device"] and ctx["soc"] == PROFILE["soc"],
                        "Wrong physical device")
            if mode == "host":
                require(ctx["workload_sha256"].lower() == workload_hash, "Host workload is not the pinned device-derived trace")
            if fixed_context is None:
                fixed_context = ctx
            require(ctx == fixed_context, "Context changed (use separate cold/warm scenarios)")
            h = evidence(run["evidence"], root, "device_log" if mode == "device" else "host_measurement")
            require(h not in hashes, "Repeated evidence file; independent runs required")
            hashes.add(h)
            if side == "B":
                checks = run.get("checks", {})
                failed = [k for k in CHECKS if checks.get(k) is False]
                if failed:
                    return {"verdict": "REGRESSION", "reason": "Failed guard: " + ", ".join(failed)}
                require(all(checks.get(k) is True for k in CHECKS), "Missing independent functional/quality guards")
            values = {}
            for key, entry in run["metrics"].items():
                require(key in metrics, "Unknown/non-measured metric: " + key)
                method = string(entry, "basis")
                require(basis.setdefault(key, method) == method, "Different extraction/method: " + key)
                values[key] = number(entry["value"])
            require(required <= values.keys(), "Missing required measured metrics: " + ", ".join(sorted(required-values.keys())))
            (a_rows if side == "A" else b_rows).append(values)
        require(abs(number(a["duration_s"])-number(b["duration_s"])) <=
                max(.1, .02*number(a["duration_s"])), "Unmatched duration")
    require(len(left_ids) == len(right_ids) == 1 and left_ids != right_ids,
            "One fixed baseline and one distinct fixed candidate required")
    keys = set(a_rows[0])
    require(all(set(row) == keys for row in a_rows+b_rows), "Missing or inconsistent guard measurements")
    result = {}
    regressions = []
    for key in sorted(keys):
        direction, threshold, unit = metrics[key]
        aa = [row[key] for row in a_rows]
        bb = [row[key] for row in b_rows]
        base, cand = median(aa), median(bb)
        noise = max(abs(x-base) for x in aa)
        gains = [direction*(b-a) for a,b in zip(aa,bb)]
        delta = median(gains)
        # Compare absolute variation to measured baseline dispersion. No composite.
        if delta < -noise and delta < 0:
            regressions.append(key)
        result[key] = {"baseline_median": base, "candidate_median": cand,
                       "unit": unit, "paired_gain": delta, "baseline_dispersion": noise,
                       "improvement_pct": 100*delta/base if base else None,
                       "threshold_pct": 100*threshold,
                       "all_pairs_improve": all(g > 0 for g in gains),
                       "passes": base > 0 and delta >= threshold*base and delta > noise and all(g > 0 for g in gains)}
    verdict = ("REGRESSION" if regressions else
               ("DEVICE_VALIDATED" if mode == "device" else "PROXY_CANDIDAT")
               if result[primary]["passes"] else "NO_GAIN")
    return {"verdict": verdict, "engine": engine, "mode": mode, "primary": primary,
            "pairs": len(pairs), "regressions": regressions, "measurements": result,
            "limitation": "Checks local provenance and declared extraction; no independent phone control or verification of numeric extraction. Host results never prove A18 Pro speed."}


def safe_evaluate(doc, root):
    try:
        return evaluate(doc, root)
    except (Insufficient, KeyError, TypeError, AttributeError, OSError, ValueError) as exc:
        return {"verdict": "NON_CONCLUANT", "reason": str(exc)}


def selftest():
    from copy import deepcopy
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        def ref(name, origin):
            path = root / name
            path.write_text("test-only fixture " + name, encoding="utf-8")
            return {"path": name, "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
                    "origin": origin, "extractor": "unit-test fixture only"}
        def fixture(mode):
            keys = DEVICE_CONTEXT if mode == "device" else HOST_CONTEXT
            ctx = dict.fromkeys(keys, "fixture")
            if mode == "device":
                ctx.update(device=PROFILE["device"], soc=PROFILE["soc"])
                names = {"native_fps": (20, 22), "speed_error_pp": (0, 0), "frame_p99_ms": (50, 40),
                         "footprint_mib": (2000, 2000), "serious_seconds": (0, 0)}
                primary = "native_fps"
            else:
                names, primary = {"elapsed_ns_per_work": (100, 80)}, "elapsed_ns_per_work"
            doc = {"schema": 1, "mode": mode, "engine": "RPCS3", "primary": primary, "pairs": []}
            if mode == "host":
                doc["device_reference"] = ref("device-reference", "device_log")
                doc["workload"] = ref("trace", "device_trace")
                ctx["workload_sha256"] = doc["workload"]["sha256"]
            for i in range(3):
                pair = {}
                for j, side in enumerate(("a", "b")):
                    name = mode + side + str(i)
                    pair[side] = {"run_id": name, "revision": side, "ipa": side,
                        "duration_s": 180, "context": dict(ctx),
                        "metrics": {k: {"value": v[j], "basis": "fixture"} for k,v in names.items()},
                        "checks": dict.fromkeys(CHECKS, True),
                        "evidence": ref(name, "device_log" if mode == "device" else "host_measurement")}
                doc["pairs"].append(pair)
            return doc
        host, device = fixture("host"), fixture("device")
        cases = [(host, "PROXY_CANDIDAT"), (device, "DEVICE_VALIDATED")]
        for doc, mutation, verdict in [
            (host, lambda d: d.update(primary="score"), "NON_CONCLUANT"),
            (device, lambda d: d["pairs"].pop(), "NON_CONCLUANT"),
            (device, lambda d: d["pairs"][1]["b"]["context"].update(scale="different"), "NON_CONCLUANT"),
            (device, lambda d: d["pairs"][0]["b"]["checks"].update(graphics=False), "REGRESSION"),
            (device, lambda d: d["pairs"][0]["b"]["evidence"].update(sha256="0"*64), "NON_CONCLUANT"),
            (device, lambda d: d["pairs"][0]["b"]["metrics"].pop("frame_p99_ms"), "NON_CONCLUANT"),
            (device, lambda d: [p["b"]["metrics"]["native_fps"].update(value=20) for p in d["pairs"]], "NO_GAIN"),
            (device, lambda d: [p["b"]["metrics"]["frame_p99_ms"].update(value=60) for p in d["pairs"]], "REGRESSION"),
            (device, lambda d: d["pairs"][1]["b"].update(evidence=d["pairs"][0]["b"]["evidence"]), "NON_CONCLUANT"),
            (device, lambda d: d.update(sustained=True), "NON_CONCLUANT"),
        ]:
            changed = deepcopy(doc)
            mutation(changed)
            cases.append((changed, verdict))
        for doc, expected in cases:
            out = safe_evaluate(doc, root)
            assert out["verdict"] == expected, (expected, out)
        print("PASS: %d functional gate checks (fixtures, not performance tests)" % len(cases))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    profile = sub.add_parser("profile")
    profile.add_argument("engine")
    compare = sub.add_parser("compare")
    compare.add_argument("manifest", type=Path)
    sub.add_parser("selftest")
    args = parser.parse_args()
    if args.command == "profile":
        print(json.dumps({**PROFILE, "engine": args.engine,
            "focus": ENGINES.get(args.engine, "Identify real execution and rendering backend"),
            "device_metrics": DEVICE, "host_metrics": HOST}, indent=2))
        return 0
    if args.command == "selftest":
        selftest()
        return 0
    try:
        doc = json.loads(args.manifest.read_text(encoding="utf-8-sig"))
        result = safe_evaluate(doc, args.manifest.resolve().parent)
    except (OSError, ValueError) as exc:
        result = {"verdict": "NON_CONCLUANT", "reason": str(exc)}
    print(json.dumps(result, indent=2, allow_nan=False))
    return {"DEVICE_VALIDATED": 0, "PROXY_CANDIDAT": 0, "NO_GAIN": 2, "NON_CONCLUANT": 3,
            "REGRESSION": 4}[result["verdict"]]


if __name__ == "__main__":
    raise SystemExit(main())
