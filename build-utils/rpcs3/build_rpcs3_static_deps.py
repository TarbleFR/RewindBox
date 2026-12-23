#!/usr/bin/env python3
"""Build and verify the pinned RPCS3 iOS static dependency bundle (LLVM 22 + FFmpeg 8.1.1).

Produces an authenticated, relocatable static dependency package built once per
pinned upstream/LLVM/FFmpeg/toolchain change and stored as a 90-day protected
GitHub Actions artifact (immune to the 10 GiB Actions cache eviction limit).
No Core dylib, IPA, or release is produced here.
"""
from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import time
from urllib.parse import urljoin

ROOT = Path(__file__).resolve().parents[2]
UPSTREAM_REPOSITORY = "https://github.com/XITRIX/rpcs3.git"
UPSTREAM_COMMIT = "22f1152783cef1f7e04af7b1c895173e28fd5b03"
IOS_DEPLOYMENT_TARGET = "16.3"
FFMPEG_VERSION = "8.1.1"
FFMPEG_SHA256 = "b6863adde98898f42602017462871b5f6333e65aec803fdd7a6308639c52edf3"
FFMPEG_REQUIRED_LIBS = ("avformat", "avcodec", "swscale", "swresample", "avutil")
LLVM_SUBMODULE = "3rdparty/llvm/llvm"
LLVM_PATCH_PATH = "build-utils/rpcs3/llvm-aarch64-ghc-emergency-spill.patch"
LLVM_APPLY_SCRIPT = "build-utils/apply_rpcs3_llvm_patch.py"
CANONICAL_MANIFEST = "build-utils/rpcs3/canonical-source.json"

# Exact 65 static LLVM 22 libraries in the transitive closure of RPCS3's
# llvm_map_components_to_libnames(AArch64 Core ExecutionEngine MCJIT Passes).
RPCS3_LLVM_LIBRARIES = (
    "LLVMAArch64AsmParser",
    "LLVMAArch64CodeGen",
    "LLVMAArch64Desc",
    "LLVMAArch64Disassembler",
    "LLVMAArch64Info",
    "LLVMAArch64Utils",
    "LLVMAggressiveInstCombine",
    "LLVMAnalysis",
    "LLVMAsmParser",
    "LLVMAsmPrinter",
    "LLVMBinaryFormat",
    "LLVMBitReader",
    "LLVMBitWriter",
    "LLVMBitstreamReader",
    "LLVMCFGuard",
    "LLVMCGData",
    "LLVMCodeGen",
    "LLVMCodeGenTypes",
    "LLVMCore",
    "LLVMCoroutines",
    "LLVMDebugInfoBTF",
    "LLVMDebugInfoCodeView",
    "LLVMDebugInfoDWARF",
    "LLVMDebugInfoDWARFLowLevel",
    "LLVMDebugInfoGSYM",
    "LLVMDebugInfoMSF",
    "LLVMDebugInfoPDB",
    "LLVMDemangle",
    "LLVMExecutionEngine",
    "LLVMFrontendAtomic",
    "LLVMFrontendDirective",
    "LLVMFrontendHLSL",
    "LLVMFrontendOffloading",
    "LLVMFrontendOpenMP",
    "LLVMGlobalISel",
    "LLVMHipStdPar",
    "LLVMIRPrinter",
    "LLVMIRReader",
    "LLVMInstCombine",
    "LLVMInstrumentation",
    "LLVMLinker",
    "LLVMMC",
    "LLVMMCDisassembler",
    "LLVMMCJIT",
    "LLVMMCParser",
    "LLVMObjCARCOpts",
    "LLVMObject",
    "LLVMObjectYAML",
    "LLVMOrcShared",
    "LLVMOrcTargetProcess",
    "LLVMPasses",
    "LLVMProfileData",
    "LLVMRemarks",
    "LLVMRuntimeDyld",
    "LLVMSandboxIR",
    "LLVMScalarOpts",
    "LLVMSelectionDAG",
    "LLVMSupport",
    "LLVMSymbolize",
    "LLVMTarget",
    "LLVMTargetParser",
    "LLVMTextAPI",
    "LLVMTransformUtils",
    "LLVMVectorize",
    "LLVMipo",
)

LLVM_SMOKE_CMAKELISTS = r'''cmake_minimum_required(VERSION 3.28)
project(rpcs3_llvm_prebuilt_smoke LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 23)
find_package(LLVM 22.1 CONFIG REQUIRED)
message(STATUS "SMOKE_LLVM_VERSION=${LLVM_VERSION}")
message(STATUS "SMOKE_LLVM_DIR=${LLVM_DIR}")
foreach(llvm_library IN LISTS LLVM_AVAILABLE_LIBS)
    if(TARGET "${llvm_library}")
        get_target_property(llvm_link_libraries "${llvm_library}" INTERFACE_LINK_LIBRARIES)
        if(llvm_link_libraries)
            list(REMOVE_ITEM llvm_link_libraries rt)
            set_property(TARGET "${llvm_library}" PROPERTY INTERFACE_LINK_LIBRARIES "${llvm_link_libraries}")
        endif()
    endif()
endforeach()
llvm_map_components_to_libnames(LLVM_LIBS AArch64 Core ExecutionEngine MCJIT Passes)
list(LENGTH LLVM_LIBS LLVM_DIRECT_LIBS_COUNT)
message(STATUS "SMOKE_LLVM_DIRECT_LIBS_COUNT=${LLVM_DIRECT_LIBS_COUNT}")
set(QUEUE ${LLVM_LIBS})
set(SEEN "")
set(RESOLVED_FILES "")
while(QUEUE)
    list(POP_FRONT QUEUE cur)
    if(cur IN_LIST SEEN)
        continue()
    endif()
    list(APPEND SEEN "${cur}")
    if(NOT TARGET "${cur}")
        message(FATAL_ERROR "Missing LLVM CMake target: ${cur}")
    endif()
    get_target_property(loc "${cur}" IMPORTED_LOCATION_RELEASE)
    if(NOT loc)
        get_target_property(loc "${cur}" IMPORTED_LOCATION)
    endif()
    if(loc)
        if(NOT EXISTS "${loc}")
            message(FATAL_ERROR "Missing LLVM static archive for ${cur}: ${loc}")
        endif()
        list(APPEND RESOLVED_FILES "${loc}")
    endif()
    get_target_property(deps "${cur}" INTERFACE_LINK_LIBRARIES)
    if(deps)
        foreach(raw_dep IN LISTS deps)
            string(REGEX REPLACE "^\\$<LINK_ONLY:([^>]+)>$" "\\1" dep "${raw_dep}")
            if(TARGET "${dep}" AND NOT dep IN_LIST SEEN)
                list(APPEND QUEUE "${dep}")
            endif()
        endforeach()
    endif()
endwhile()
list(LENGTH RESOLVED_FILES LLVM_TRANSITIVE_LIBS_COUNT)
message(STATUS "SMOKE_LLVM_TRANSITIVE_LIBS_COUNT=${LLVM_TRANSITIVE_LIBS_COUNT}")
string(JOIN ";" RESOLVED_JOINED ${RESOLVED_FILES})
file(WRITE "${CMAKE_BINARY_DIR}/resolved_llvm_libs.txt" "${RESOLVED_JOINED}\n")
add_library(llvm_smoke STATIC smoke.cpp)
target_include_directories(llvm_smoke SYSTEM PRIVATE ${LLVM_INCLUDE_DIRS})
separate_arguments(LLVM_DEFINITIONS_LIST NATIVE_COMMAND ${LLVM_DEFINITIONS})
target_compile_definitions(llvm_smoke PRIVATE ${LLVM_DEFINITIONS_LIST} LLVM_AVAILABLE)
target_compile_options(llvm_smoke PRIVATE -fno-exceptions -fno-rtti)
target_link_libraries(llvm_smoke PRIVATE ${LLVM_LIBS})
'''

LLVM_SMOKE_CPP = r'''#include <llvm/IR/IRBuilder.h>
#include <llvm/IR/IntrinsicsAArch64.h>
#include <llvm/IR/LLVMContext.h>
#include <llvm/IR/Module.h>
#include <llvm/MC/TargetRegistry.h>
#include <llvm/Support/TargetSelect.h>

extern "C" int rbx_llvm_smoke_probe() {
    llvm::InitializeAllTargetInfos();
    llvm::LLVMContext ctx;
    llvm::Module mod("smoke", ctx);
    llvm::IRBuilder<> builder(ctx);
    return mod.getName().empty() ? 1 : 0;
}
'''


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as stream:
        while chunk := stream.read(1024 * 1024):
            h.update(chunk)
    return h.hexdigest()


def load_archive_inspector():
    path = Path(__file__).with_name("build_moltenvk_deferred_cache.py")
    spec = importlib.util.spec_from_file_location("mvk_archive_inspector", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.inspect_archive


def dereference_symlinks(root: Path) -> int:
    """Replace internal file symlinks with regular copies; reject escaping or directory symlinks."""
    resolved_root = root.resolve()
    replaced = 0
    for path in sorted(root.rglob("*")):
        if not path.is_symlink():
            continue
        target = path.resolve(strict=True)
        if not target.is_relative_to(resolved_root) or not target.is_file():
            raise ValueError(f"unsafe or non-file symlink in static dependency prefix: {path} -> {target}")
        data = target.read_bytes()
        path.unlink()
        path.write_bytes(data)
        replaced += 1
    return replaced


def file_manifest(root: Path) -> dict[str, dict[str, object]]:
    result = {}
    for path in sorted(root.rglob("*")):
        if path.is_symlink():
            raise ValueError(f"package contains a symbolic link: {path}")
        if path.is_file():
            result[path.relative_to(root).as_posix()] = {
                "bytes": path.stat().st_size,
                "sha256": sha256_file(path),
            }
    return result


def resolve_submodule_url(base_repo_url: str, raw_url: str) -> str:
    """Resolve a .gitmodules URL (including relative ../../ paths) against the superproject URL."""
    raw_url = raw_url.strip()
    if raw_url.startswith(("https://", "http://", "ssh://", "git://")):
        return raw_url
    base = base_repo_url.rstrip("/")
    if not base.endswith("/"):
        base += "/"
    resolved = urljoin(base, raw_url)
    if not resolved.startswith("https://"):
        raise ValueError(f"unexpected resolved submodule URL: {raw_url!r} -> {resolved!r}")
    return resolved


def parse_git_submodules(source: Path) -> dict[str, str]:
    raw = subprocess.check_output(["git", "-C", str(source), "ls-tree", "-rz", "HEAD"])
    modules = {}
    for entry in raw.split(b"\0"):
        if not entry:
            continue
        meta, name = entry.split(b"\t", 1)
        _mode, kind, blob = meta.decode().split()
        if kind == "commit":
            modules[name.decode()] = blob
    return modules


class Runner:
    def __init__(self, logs: Path):
        self.logs = logs
        self.commands: list[dict[str, object]] = []

    def run(self, argv, *, cwd: Path | None = None, env: dict[str, str] | None = None, stream_stdout: bool = False) -> str:
        index = len(self.commands) + 1
        label = Path(str(argv[0])).name
        log_path = self.logs / f"{index:02d}-{label}.log"
        started = time.monotonic()
        cmd = [str(a) for a in argv]
        with log_path.open("wb") as log:
            proc = subprocess.Popen(cmd, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            assert proc.stdout is not None
            for chunk in iter(lambda: proc.stdout.read1(65536), b""):
                log.write(chunk)
                if stream_stdout:
                    sys.stdout.buffer.write(chunk)
                    sys.stdout.buffer.flush()
            code = proc.wait()
        elapsed = round(time.monotonic() - started, 3)
        self.commands.append({
            "argv": cmd,
            "cwd": str(cwd) if cwd else None,
            "exit_code": code,
            "seconds": elapsed,
            "log": log_path.name,
            "log_sha256": sha256_file(log_path),
        })
        if code != 0:
            tail = log_path.read_text(errors="replace").splitlines()[-80:]
            print("\n".join(tail), file=sys.stderr, flush=True)
            raise RuntimeError(f"command failed ({code}): {' '.join(cmd)}; see {log_path}")
        return log_path.read_text(errors="replace").strip()


def check_offline() -> dict[str, object]:
    manifest = json.loads((ROOT / CANONICAL_MANIFEST).read_bytes())
    llvm_info = manifest["llvm_aarch64_ghc_patch"]
    patch_sha = sha256_file(ROOT / LLVM_PATCH_PATH)
    if manifest["upstream_commit"] != UPSTREAM_COMMIT:
        raise ValueError("UPSTREAM_COMMIT differs from canonical-source.json")
    if patch_sha != llvm_info["patch_sha256"]:
        raise ValueError("LLVM patch digest differs from canonical-source.json")
    return {
        "status": "offline_contract_ok",
        "upstream_commit": UPSTREAM_COMMIT,
        "llvm_commit": llvm_info["llvm_commit"],
        "llvm_patch_sha256": patch_sha,
        "ffmpeg_version": FFMPEG_VERSION,
        "ffmpeg_sha256": FFMPEG_SHA256,
    }


def produce(args) -> dict[str, object]:
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        raise RuntimeError("RPCS3 static dependencies require Apple Silicon macOS with Xcode")
    work = args.work_root.resolve()
    output = args.output.resolve()
    if work == output or work in output.parents or output in work.parents:
        raise ValueError("work_root and output must be separate directories")
    if work.exists() or output.exists():
        raise ValueError("work_root and output must be new dedicated directories")

    offline = check_offline()
    manifest = json.loads((ROOT / CANONICAL_MANIFEST).read_bytes())
    llvm_expected = manifest["llvm_aarch64_ghc_patch"]
    inspect_archive = load_archive_inspector()

    work.mkdir(parents=True)
    output.mkdir(parents=True)
    logs = output / "logs"
    logs.mkdir()
    run = Runner(logs)

    host_llvm_root = Path(os.environ.get("HOST_LLVM_ROOT") or run.run(["brew", "--prefix", "llvm@22"])).resolve()
    cc = host_llvm_root / "bin/clang"
    cxx = host_llvm_root / "bin/clang++"
    tblgen = host_llvm_root / "bin/llvm-tblgen"
    for tool in (cc, cxx, tblgen):
        if not tool.is_file():
            raise RuntimeError(f"missing Homebrew llvm@22 tool: {tool}")

    sdkroot = run.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"])
    ar = run.run(["xcrun", "--sdk", "iphoneos", "--find", "ar"])
    ranlib = run.run(["xcrun", "--sdk", "iphoneos", "--find", "ranlib"])
    strip = run.run(["xcrun", "--sdk", "iphoneos", "--find", "strip"])
    nm = run.run(["xcrun", "--sdk", "iphoneos", "--find", "nm"])
    apple_clang = run.run(["xcrun", "--sdk", "iphoneos", "--find", "clang"])
    apple_res_dir = run.run([apple_clang, "--print-resource-dir"])
    ios_compiler_rt = Path(apple_res_dir) / "lib/darwin/libclang_rt.ios.a"
    if not ios_compiler_rt.is_file():
        raise RuntimeError(f"missing iOS compiler runtime: {ios_compiler_rt}")

    jobs = str(max(1, int(os.environ.get("BUILD_JOBS") or os.cpu_count() or 3)))
    target = f"arm64-apple-ios{IOS_DEPLOYMENT_TARGET}"
    # Never leak SDKROOT into CMake so LLVM's host NATIVE sub-build uses macOS SDK cleanly.
    clean_env = {k: v for k, v in os.environ.items() if k != "SDKROOT"}

    receipt: dict[str, object] = {
        "schema": 1,
        "component": "RewindBox RPCS3 iOS static dependencies (LLVM 22 + FFmpeg 8.1.1)",
        "status": "started",
        "upstream_repository": UPSTREAM_REPOSITORY,
        "upstream_commit": UPSTREAM_COMMIT,
        "ios_deployment_target": IOS_DEPLOYMENT_TARGET,
        "target_triple": target,
        "host": {
            "system": platform.system(),
            "machine": platform.machine(),
            "jobs": int(jobs),
            "xcode": run.run(["xcodebuild", "-version"]),
            "ios_sdk_version": run.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-version"]),
            "ios_sdk_build": run.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-build-version"]),
            "clang": run.run([cxx, "--version"]).splitlines()[0],
        },
        "inputs": {
            "producer": "build-utils/rpcs3/build_rpcs3_static_deps.py",
            "producer_sha256": sha256_file(Path(__file__)),
            "llvm_patch": LLVM_PATCH_PATH,
            "llvm_patch_sha256": offline["llvm_patch_sha256"],
            "llvm_apply_script": LLVM_APPLY_SCRIPT,
            "llvm_apply_script_sha256": sha256_file(ROOT / LLVM_APPLY_SCRIPT),
            "ffmpeg_version": FFMPEG_VERSION,
            "ffmpeg_sha256": FFMPEG_SHA256,
        },
        "core_built": False,
        "ipa_built": False,
        "device_tested": False,
    }

    try:
        # 1. Build & verify static iOS arm64 FFmpeg 8.1.1 first (~3 min, fast fail)
        print(f"==> 1/3 Build static iOS arm64 FFmpeg {FFMPEG_VERSION} (jobs={jobs})", flush=True)
        ffmpeg_archive = work / f"ffmpeg-{FFMPEG_VERSION}.tar.xz"
        ffmpeg_src = work / f"ffmpeg-{FFMPEG_VERSION}"
        ffmpeg_prefix = output / f"ffmpeg-{FFMPEG_VERSION}-ios-arm64"
        run.run([
            "curl", "-fL", "--retry", "4", "--retry-delay", "2",
            f"https://ffmpeg.org/releases/ffmpeg-{FFMPEG_VERSION}.tar.xz",
            "-o", ffmpeg_archive,
        ])
        if sha256_file(ffmpeg_archive) != FFMPEG_SHA256:
            raise ValueError("FFmpeg source archive SHA-256 mismatch")
        run.run(["tar", "-xJf", ffmpeg_archive, "-C", work])
        run.run([
            "./configure",
            f"--prefix={ffmpeg_prefix}",
            "--target-os=darwin", "--arch=arm64", "--enable-cross-compile",
            f"--cc={cc}", f"--cxx={cxx}", f"--ar={ar}", f"--ranlib={ranlib}", f"--strip={strip}", f"--nm={nm}",
            f"--sysroot={sdkroot}",
            f"--extra-cflags=-target {target} -isysroot {sdkroot} -fPIC",
            f"--extra-cxxflags=-target {target} -isysroot {sdkroot} -fPIC",
            f"--extra-ldflags=-target {target} -isysroot {sdkroot}",
            "--disable-shared", "--enable-static", "--enable-pic",
            "--disable-programs", "--disable-doc", "--disable-debug",
            "--disable-avdevice", "--disable-avfilter", "--disable-network", "--disable-autodetect",
        ], cwd=ffmpeg_src, env=clean_env)
        run.run(["make", f"-j{jobs}"], cwd=ffmpeg_src, env=clean_env)
        run.run(["make", "install"], cwd=ffmpeg_src, env=clean_env)
        dereference_symlinks(ffmpeg_prefix)

        ffversion = (ffmpeg_prefix / "include/libavutil/ffversion.h").read_text(encoding="utf-8")
        if not re.search(r'^#define FFMPEG_VERSION "8\.1\.1"$', ffversion, re.M):
            raise ValueError("FFmpeg version header mismatch")
        ffmpeg_archive_validation = {}
        for lib in FFMPEG_REQUIRED_LIBS:
            lib_path = ffmpeg_prefix / "lib" / f"lib{lib}.a"
            ffmpeg_archive_validation[lib_path.name] = inspect_archive(lib_path, "ios")
        print(f"PASS: FFmpeg {FFMPEG_VERSION} iOS arm64 verified ({len(ffmpeg_archive_validation)} archives)", flush=True)

        # 2. Fetch exact pinned XITRIX/rpcs3 commit and directly fetch exact pinned LLVM commit
        src = work / "rpcs3-llvm"
        print("==> 2/3 Fetch pinned XITRIX/rpcs3 + exact LLVM submodule commit", flush=True)
        run.run(["git", "init", "-q", src])
        run.run(["git", "-C", src, "remote", "add", "origin", UPSTREAM_REPOSITORY])
        run.run(["git", "-C", src, "fetch", "--depth", "1", "--no-tags", "origin", UPSTREAM_COMMIT])
        run.run(["git", "-C", src, "checkout", "-q", "--detach", "FETCH_HEAD"])
        if run.run(["git", "-C", src, "rev-parse", "HEAD"]) != UPSTREAM_COMMIT:
            raise ValueError("RPCS3 upstream commit mismatch")
        gitlinks = parse_git_submodules(src)
        if gitlinks.get(LLVM_SUBMODULE) != llvm_expected["llvm_commit"]:
            raise ValueError("LLVM submodule gitlink mismatch")

        llvm_dir = src / LLVM_SUBMODULE
        raw_llvm_url = run.run(["git", "-C", src, "config", "--file", ".gitmodules", "--get", "submodule.3rdparty/llvm/llvm.url"])
        llvm_url = resolve_submodule_url(UPSTREAM_REPOSITORY, raw_llvm_url)
        run.run(["git", "init", "-q", llvm_dir])
        run.run(["git", "-C", llvm_dir, "remote", "add", "origin", llvm_url])
        run.run(["git", "-C", llvm_dir, "fetch", "--depth", "1", "--no-tags", "origin", llvm_expected["llvm_commit"]])
        run.run(["git", "-C", llvm_dir, "checkout", "-q", "--detach", "FETCH_HEAD"])
        run.run([sys.executable, ROOT / LLVM_APPLY_SCRIPT, src], cwd=ROOT, stream_stdout=True)
        llvm_patched_file = llvm_dir / "llvm/lib/Target/AArch64/AArch64FrameLowering.cpp"
        if sha256_file(llvm_patched_file) != llvm_expected["postimage_sha256"]:
            raise ValueError("LLVM GHC emergency spill postimage mismatch")

        # 3. Build & install standalone static iOS arm64 LLVM 22 (exact 65 RPCS3 libs, zero ThinLTO!)
        print(f"==> 3/3 Build static iOS arm64 LLVM 22 ({len(RPCS3_LLVM_LIBRARIES)} libs, jobs={jobs})", flush=True)
        llvm_build = work / "llvm-build"
        llvm_prefix = output / "llvm-22-ios-arm64"
        llvm_flags = (
            f"-DRPCS3_IOS=1 "
            f"-ffile-prefix-map={src}=rpcs3 "
            f"-ffile-prefix-map={llvm_build}=rpcs3-build "
            f"-fdebug-compilation-dir=. -fcoverage-compilation-dir=. -w"
        )
        dist_components = ";".join((*RPCS3_LLVM_LIBRARIES, "llvm-headers", "cmake-exports"))
        run.run([
            "cmake",
            "-S", llvm_dir / "llvm",
            "-B", llvm_build,
            "-G", "Ninja",
            "-DCMAKE_SYSTEM_NAME=iOS",
            "-DCMAKE_SYSTEM_PROCESSOR=arm64",
            f"-DCMAKE_OSX_SYSROOT={sdkroot}",
            "-DCMAKE_OSX_ARCHITECTURES=arm64",
            f"-DCMAKE_OSX_DEPLOYMENT_TARGET={IOS_DEPLOYMENT_TARGET}",
            "-DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY",
            "-DCMAKE_BUILD_TYPE=Release",
            "-DCMAKE_POSITION_INDEPENDENT_CODE=ON",
            "-DCMAKE_CXX_SCAN_FOR_MODULES=OFF",
            f"-DCMAKE_C_COMPILER={cc}",
            f"-DCMAKE_CXX_COMPILER={cxx}",
            f"-DCMAKE_C_COMPILER_TARGET={target}",
            f"-DCMAKE_CXX_COMPILER_TARGET={target}",
            f"-DCMAKE_CXX_STANDARD_LIBRARIES={ios_compiler_rt}",
            f"-DCMAKE_C_FLAGS={llvm_flags}",
            f"-DCMAKE_CXX_FLAGS={llvm_flags}",
            f"-DCMAKE_INSTALL_PREFIX={llvm_prefix}",
            f"-DLLVM_NATIVE_TOOL_DIR={host_llvm_root / 'bin'}",
            f"-DLLVM_TABLEGEN={tblgen}",
            "-DLLVM_TARGETS_TO_BUILD=AArch64",
            "-DLLVM_BUILD_RUNTIME=OFF",
            "-DLLVM_BUILD_TOOLS=OFF",
            "-DLLVM_INCLUDE_TOOLS=OFF",
            "-DLLVM_BUILD_UTILS=OFF",
            "-DLLVM_INCLUDE_UTILS=OFF",
            "-DLLVM_INCLUDE_TESTS=OFF",
            "-DLLVM_INCLUDE_EXAMPLES=OFF",
            "-DLLVM_INCLUDE_BENCHMARKS=OFF",
            "-DLLVM_INCLUDE_DOCS=OFF",
            "-DLLVM_ENABLE_WARNINGS=OFF",
            "-DLLVM_ENABLE_EH=OFF",
            "-DLLVM_ENABLE_RTTI=OFF",
            "-DLLVM_ENABLE_PIC=ON",
            "-DLLVM_ENABLE_ZLIB=OFF",
            "-DLLVM_ENABLE_ZSTD=OFF",
            "-DLLVM_ENABLE_LIBXML2=OFF",
            "-DLLVM_ENABLE_FFI=OFF",
            "-DLLVM_INSTALL_TOOLCHAIN_ONLY=OFF",
            "-DLLVM_BUILD_LLVM_DYLIB=OFF",
            "-DLLVM_LINK_LLVM_DYLIB=OFF",
            f"-DLLVM_DISTRIBUTION_COMPONENTS={dist_components}",
        ], env=clean_env, stream_stdout=True)
        run.run(["cmake", "--build", llvm_build, "--target", "distribution", "--parallel", jobs], env=clean_env, stream_stdout=True)
        run.run(["cmake", "--build", llvm_build, "--target", "install-distribution", "--parallel", jobs], env=clean_env)

        if sha256_file(llvm_patched_file) != llvm_expected["postimage_sha256"]:
            raise ValueError("LLVM source changed during build")
        for extra_dir in ("share", "bin", "libexec"):
            p = llvm_prefix / extra_dir
            if p.exists():
                shutil.rmtree(p)
        dereference_symlinks(llvm_prefix)

        llvm_archives = sorted((llvm_prefix / "lib").glob("libLLVM*.a"))
        if len(llvm_archives) < 60:
            raise RuntimeError(f"expected >=60 libLLVM*.a archives, got {len(llvm_archives)}")
        llvm_archive_validation = {}
        total_llvm_objects = 0
        for archive in llvm_archives:
            # inspect_archive verifies EVERY Mach-O object header (0xcffaedfe arm64 iOS <=16.3),
            # proving zero ThinLTO LLVM bitcode objects leaked into any libLLVM*.a.
            info = inspect_archive(archive, "ios")
            llvm_archive_validation[archive.name] = info
            total_llvm_objects += info["objects"]

        # Relocatability + find_package(LLVM CONFIG) + transitive closure + iOS arm64 header compile smoke test
        print("==> Smoke-test relocated prebuilt LLVM 22 iOS SDK", flush=True)
        relocated_root = work / "relocated-llvm-smoke"
        relocated_llvm = relocated_root / "llvm-sdk"
        shutil.copytree(llvm_prefix, relocated_llvm, symlinks=False)
        smoke_src = relocated_root / "src"
        smoke_build = relocated_root / "build"
        smoke_src.mkdir()
        (smoke_src / "CMakeLists.txt").write_text(LLVM_SMOKE_CMAKELISTS, encoding="utf-8")
        (smoke_src / "smoke.cpp").write_text(LLVM_SMOKE_CPP, encoding="utf-8")
        run.run([
            "cmake",
            "-S", smoke_src,
            "-B", smoke_build,
            "-G", "Ninja",
            "-DCMAKE_SYSTEM_NAME=iOS",
            "-DCMAKE_SYSTEM_PROCESSOR=arm64",
            f"-DCMAKE_OSX_SYSROOT={sdkroot}",
            "-DCMAKE_OSX_ARCHITECTURES=arm64",
            f"-DCMAKE_OSX_DEPLOYMENT_TARGET={IOS_DEPLOYMENT_TARGET}",
            "-DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY",
            "-DCMAKE_BUILD_TYPE=Release",
            "-DCMAKE_CXX_SCAN_FOR_MODULES=OFF",
            f"-DCMAKE_C_COMPILER={cc}",
            f"-DCMAKE_CXX_COMPILER={cxx}",
            f"-DCMAKE_C_COMPILER_TARGET={target}",
            f"-DCMAKE_CXX_COMPILER_TARGET={target}",
            f"-DCMAKE_FIND_ROOT_PATH={relocated_llvm};{sdkroot}",
            f"-DLLVM_DIR={relocated_llvm / 'lib/cmake/llvm'}",
        ], env=clean_env, stream_stdout=True)
        run.run(["cmake", "--build", smoke_build, "--parallel", jobs], env=clean_env, stream_stdout=True)
        resolved_lines = [p for p in (smoke_build / "resolved_llvm_libs.txt").read_text().strip().split(";") if p]
        if len(resolved_lines) < 60:
            raise RuntimeError(f"expected >=60 transitive RPCS3 LLVM_LIBS, got {len(resolved_lines)}")
        for resolved in resolved_lines:
            if not Path(resolved).resolve().is_relative_to(relocated_llvm.resolve()):
                raise RuntimeError(f"LLVM target escaped relocated prefix: {resolved}")
        shutil.rmtree(relocated_root)

        receipt.update({
            "status": "static_deps_built",
            "llvm": {
                "directory": "llvm-22-ios-arm64",
                "submodule": LLVM_SUBMODULE,
                "commit": llvm_expected["llvm_commit"],
                "patch_sha256": llvm_expected["patch_sha256"],
                "postimage_sha256": llvm_expected["postimage_sha256"],
                "archives_count": len(llvm_archives),
                "total_objects": total_llvm_objects,
                "smoke_resolved_libs_count": len(resolved_lines),
                "smoke_resolved_libs": sorted(Path(p).name for p in resolved_lines),
                "archive_validation": llvm_archive_validation,
                "files": file_manifest(llvm_prefix),
            },
            "ffmpeg": {
                "directory": f"ffmpeg-{FFMPEG_VERSION}-ios-arm64",
                "version": FFMPEG_VERSION,
                "source_sha256": FFMPEG_SHA256,
                "archive_validation": ffmpeg_archive_validation,
                "files": file_manifest(ffmpeg_prefix),
            },
        })
        return receipt
    except Exception as exc:
        receipt["status"] = "failed"
        receipt["error"] = str(exc)
        raise
    finally:
        receipt["commands"] = run.commands
        (output / "receipt.json").write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work-root", type=Path)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--check-only", action="store_true")
    args = parser.parse_args()
    if args.check_only:
        print(json.dumps(check_offline(), indent=2))
        return 0
    if not args.work_root or not args.output:
        parser.error("--work-root and --output are required unless --check-only is set")
    receipt = produce(args)
    print(json.dumps({
        "status": receipt["status"],
        "llvm_archives": receipt["llvm"]["archives_count"],
        "llvm_objects": receipt["llvm"]["total_objects"],
        "ffmpeg_libs": len(receipt["ffmpeg"]["archive_validation"]),
        "receipt": str(args.output.resolve() / "receipt.json"),
    }, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
