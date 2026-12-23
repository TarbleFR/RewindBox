#!/usr/bin/env bash
# Build only the pinned managed engine. No firmware, keys or games are fetched.
set -euo pipefail
TASK_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SOURCE_DIR="${1:?MeloNX source directory required}"
SOURCE_DIR="$(cd "$SOURCE_DIR" && pwd)"
LIBHAC_DIR="$(cd "${2:?LibHac source directory required}" && pwd)"
python3 - "$TASK_ROOT" "$SOURCE_DIR" <<'PY'
import json, subprocess, sys
from pathlib import Path
root, source = map(Path, sys.argv[1:])
pin = json.loads((root / 'build-utils/melonx/source.json').read_text())
actual = subprocess.check_output(['git', '-C', str(source), 'rev-parse', 'HEAD'], text=True).strip()
assert actual == pin['revision'], (actual, pin['revision'])
assert not subprocess.check_output(['git', '-C', str(source), 'status', '--porcelain'], text=True).strip()
# Pin SDK resolution as well as the installation. Upstream's latestFeature
# otherwise silently chooses the runner's preinstalled 10.0.401 SDK.
global_json = json.loads((source / 'global.json').read_text())
assert global_json['sdk']['version'] == pin['dotnet']
assert global_json['sdk']['rollForward'] == 'latestFeature'
global_json['sdk']['rollForward'] = 'disable'
(source / 'global.json').write_text(json.dumps(global_json, indent=2) + '\n')
# Retain the official declared feed. Both its current namespace and the
# migrated projects namespace lack alpha.129; the former host is unreachable.
# Exact unsuccessful probes are recorded in the integration audit. Do not
# substitute an older LibHac API or an unverified binary.
nuget = source / 'nuget.config'
config = nuget.read_text(encoding='utf-8-sig')
old_feed = 'https://starforgejo.dev/api/packages/Ryulynx/nuget/index.json'
assert config.count(old_feed) == 1
nuget.write_text(config.replace(old_feed, pin['libHacFeed']), encoding='utf-8')
PY
mkdir -p "$TASK_ROOT/dist/melonx"
cd "$SOURCE_DIR"
dotnet --info
test "$(dotnet --version)" = '10.0.100'
dotnet workload install mobile-librarybuilder --skip-manifest-update
python3 "$TASK_ROOT/build-utils/melonx/build_libhac.py" "$SOURCE_DIR" "$LIBHAC_DIR"
python3 "$TASK_ROOT/build-utils/melonx/prepare_embedded.py" "$SOURCE_DIR"
# RewindBox (adapt_native_opus): libopus 1.5.2, compiled into the Core by the project's RewindBoxNativeOpus target, from
# its release archive (BSD-3-Clause), whose SHA-256 is fixed here. The target reads the extracted directory from
# REWINDBOX_OPUS_ROOT.
OPUS_ARCHIVE_SHA256='65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1'
OPUS_DIRECTORY="$TASK_ROOT/.native-sources/libopus"
OPUS_ARCHIVE="$OPUS_DIRECTORY/opus-1.5.2.tar.gz"
mkdir -p "$OPUS_DIRECTORY"
if [ ! -f "$OPUS_ARCHIVE" ] || [ "$(shasum -a 256 "$OPUS_ARCHIVE" | cut -d ' ' -f 1)" != "$OPUS_ARCHIVE_SHA256" ]; then
  rm -f "$OPUS_ARCHIVE"
  curl -fsSL --retry 4 --retry-delay 5 -o "$OPUS_ARCHIVE" 'https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz' ||
    curl -fsSL --retry 4 --retry-delay 5 -o "$OPUS_ARCHIVE" 'https://github.com/xiph/opus/releases/download/v1.5.2/opus-1.5.2.tar.gz'
fi
if [ "$(shasum -a 256 "$OPUS_ARCHIVE" | cut -d ' ' -f 1)" != "$OPUS_ARCHIVE_SHA256" ]; then
  echo "RewindBox native Opus: opus-1.5.2.tar.gz does not have the fixed SHA-256" >&2
  exit 1
fi
rm -rf "$OPUS_DIRECTORY/opus-1.5.2"
tar -xzf "$OPUS_ARCHIVE" -C "$OPUS_DIRECTORY"
export REWINDBOX_OPUS_ROOT="$OPUS_DIRECTORY/opus-1.5.2"
test -s "$REWINDBOX_OPUS_ROOT/include/opus.h"
test -s "$REWINDBOX_OPUS_ROOT/COPYING"
export REWINDBOX_METAL_RHI_ROOT="$TASK_ROOT/native/melonx_metal/rhi"
test -s "$REWINDBOX_METAL_RHI_ROOT/include/melonx_metal_rhi.h"

# RewindBox (adapt_metal_rhi_foundation): pinned Khronos SPIRV-Cross (MoltenVK 1.4.2 rev) compiled with
# -DSPIRV_CROSS_NAMESPACE_OVERRIDE=rbx_spirv_cross into libRewindBoxMetalRhi.a via REWINDBOX_SPIRV_CROSS_ROOT.
SPIRV_CROSS_COMMIT='6c09849fe88c48eaed08413aa022aaa136a3a057'
SPIRV_CROSS_ARCHIVE_SHA256='b81b9956289950570953738e666a031ca32ff64e4fc925eba89f227c42109518'
SPIRV_CROSS_DIRECTORY="$TASK_ROOT/.native-sources/spirv-cross"
SPIRV_CROSS_ARCHIVE="$SPIRV_CROSS_DIRECTORY/SPIRV-Cross-$SPIRV_CROSS_COMMIT.tar.gz"
mkdir -p "$SPIRV_CROSS_DIRECTORY"
if [ ! -f "$SPIRV_CROSS_ARCHIVE" ] || [ "$(shasum -a 256 "$SPIRV_CROSS_ARCHIVE" | cut -d ' ' -f 1)" != "$SPIRV_CROSS_ARCHIVE_SHA256" ]; then
  rm -f "$SPIRV_CROSS_ARCHIVE"
  curl -fsSL --retry 4 --retry-delay 5 -o "$SPIRV_CROSS_ARCHIVE" "https://github.com/KhronosGroup/SPIRV-Cross/archive/$SPIRV_CROSS_COMMIT.tar.gz"
fi
if [ "$(shasum -a 256 "$SPIRV_CROSS_ARCHIVE" | cut -d ' ' -f 1)" != "$SPIRV_CROSS_ARCHIVE_SHA256" ]; then
  echo "RewindBox Metal RHI: SPIRV-Cross-$SPIRV_CROSS_COMMIT.tar.gz does not have the fixed SHA-256" >&2
  exit 1
fi
rm -rf "$SPIRV_CROSS_DIRECTORY/SPIRV-Cross-$SPIRV_CROSS_COMMIT"
tar -xzf "$SPIRV_CROSS_ARCHIVE" -C "$SPIRV_CROSS_DIRECTORY"
export REWINDBOX_SPIRV_CROSS_ROOT="$SPIRV_CROSS_DIRECTORY/SPIRV-Cross-$SPIRV_CROSS_COMMIT"
test -s "$REWINDBOX_SPIRV_CROSS_ROOT/spirv_msl.cpp"
test -s "$REWINDBOX_SPIRV_CROSS_ROOT/LICENSE"
RUNTIME_TARGETS=(ios-arm64)
if [ "${MELONX_BUILD_SIMULATOR:-0}" = '1' ]; then RUNTIME_TARGETS+=(iossimulator-arm64); fi
for MELONX_RUNTIME in "${RUNTIME_TARGETS[@]}"; do
export MELONX_RUNTIME
python3 - <<'PY_PUBLISH'
import os, subprocess
# Library-builder selects its NativeAOT runtime in publishing mode. A separate
# restore followed by --no-restore omits that runtime even with SelfContained.
# Let publish perform its own matching restore, as the upstream build does.
# The missing LibHac feed is now local; retain a bound on the whole operation.
subprocess.run(['dotnet', 'publish', 'src/Ryujinx.Library', '-c', 'Release', '-r', os.environ['MELONX_RUNTIME'], '--self-contained', 'true', '-p:ExtraDefineConstants=DISABLE_UPDATER', '-p:NativeLib=Shared'], check=True, timeout=1800)
PY_PUBLISH
CORE="$SOURCE_DIR/src/Ryujinx.Library/bin/Release/net10.0/$MELONX_RUNTIME/native/Ryujinx.Library.dylib"
test -s "$CORE"
# Retain the successfully compiled binary even if a subsequent audit fails.
mkdir -p "$TASK_ROOT/dist/melonx/$MELONX_RUNTIME"
cp "$CORE" "$TASK_ROOT/dist/melonx/$MELONX_RUNTIME/"
# RewindBox: the engine's symbol map (address, kind, name; nm -n of the library's own symbol table), to read the
# image+offset addresses of the host stall journal ([MeloNX:stall], MeloNXStallWatch) and of crash reports. NativeAOT
# publishes the library stripped and keeps its symbols in the dSYM beside it; the binary itself is unchanged.
if [ -d "$CORE.dSYM" ]; then
  SYMBOLS="$CORE.dSYM/Contents/Resources/DWARF/$(basename "$CORE")"
else
  SYMBOLS="$CORE"
fi
xcrun nm -n --defined-only "$SYMBOLS" | gzip -9 > "$TASK_ROOT/dist/melonx/$MELONX_RUNTIME/Ryujinx.Library.symbols.txt.gz"
xcrun dwarfdump --uuid "$CORE" > "$TASK_ROOT/dist/melonx/$MELONX_RUNTIME/Ryujinx.Library.uuid.txt"
xcrun lipo "$CORE" -verify_arch arm64
xcrun nm -gU "$CORE" > "$TASK_ROOT/dist/melonx/exports.txt"
# RewindBox (adapt_runtime_yield): the linked library must hold the Core's own sched_yield. Its references bind to the
# definition compiled into the image, so sched_yield is no longer imported from libSystem, thread_switch and swtch_pri
# (the two calls of that definition) are, and the marker string is in the image. Without all of it the yields of the
# runtime's locks would still be the system library's.
YIELD_IMPORTS="$(xcrun nm -u "$CORE")"
if grep -Eq '(^|[[:space:]])_sched_yield$' <<<"$YIELD_IMPORTS"; then
  echo "RewindBox runtime yield: $MELONX_RUNTIME still imports sched_yield" >&2
  exit 1
fi
for YIELD_IMPORT in _thread_switch _swtch_pri; do
  if ! grep -Eq "(^|[[:space:]])${YIELD_IMPORT}\$" <<<"$YIELD_IMPORTS"; then
    echo "RewindBox runtime yield: $MELONX_RUNTIME does not import $YIELD_IMPORT" >&2
    exit 1
  fi
done
if ! grep -aq 'RewindBox runtime yield 1: sched_yield is thread_switch(0, 0, 0) outside thread suspension and background collection' "$CORE"; then
  echo "RewindBox runtime yield: the marker is missing from $MELONX_RUNTIME" >&2
  exit 1
fi
echo "RewindBox runtime yield: $MELONX_RUNTIME binds sched_yield to its own definition (thread_switch and swtch_pri imported)"
# adapt_bgc_suspension_pending: the same C file holds the collector's suspension flag at 1 during a background collection.
if ! grep -aq 'RewindBox suspension pending 1: g_fSuspensionPending is 1 while a background collection runs' "$CORE"; then
  echo "RewindBox suspension pending: the marker is missing from $MELONX_RUNTIME" >&2
  exit 1
fi
echo "RewindBox suspension pending: $MELONX_RUNTIME linked against the collector's g_fSuspensionPending"
# RewindBox (adapt_native_opus): the linked library must hold libopus and bind HardwareOpusDecoder's calls inside the
# image: libopus' file name (__FILE__ of opus_decode_native's assertions, mapped to the archive's directory) is in it,
# and no opus_ symbol is imported (the DirectPInvoke calls bound to the hidden definitions) or exported.
if ! grep -aq 'opus-1.5.2/src/opus_decoder.c' "$CORE"; then
  echo "RewindBox native Opus: libopus is missing from $MELONX_RUNTIME" >&2
  exit 1
fi
if grep -Eq '(^|[[:space:]])_opus_' <<<"$YIELD_IMPORTS"; then
  echo "RewindBox native Opus: $MELONX_RUNTIME imports an opus_ symbol" >&2
  exit 1
fi
if grep -Eq '(^|[[:space:]])_opus_' "$TASK_ROOT/dist/melonx/exports.txt"; then
  echo "RewindBox native Opus: $MELONX_RUNTIME exports an opus_ symbol" >&2
  exit 1
fi
echo "RewindBox native Opus: $MELONX_RUNTIME holds libopus 1.5.2, bound inside the image (no opus_ import or export)"
# RewindBox (adapt_metal_rhi_foundation): native Apple Metal RHI static library (Phase 0-1), bound via DirectPInvoke.
if ! grep -aq 'RewindBoxMetalRhi 1: native Metal RHI static library' "$CORE"; then
  echo "RewindBox Metal RHI: the marker is missing from $MELONX_RUNTIME" >&2
  exit 1
fi
if grep -Eq '(^|[[:space:]])_rbx_metal_' <<<"$YIELD_IMPORTS"; then
  echo "RewindBox Metal RHI: $MELONX_RUNTIME imports an rbx_metal_ symbol" >&2
  exit 1
fi
if grep -Eq '(^|[[:space:]])_rbx_metal_' "$TASK_ROOT/dist/melonx/exports.txt"; then
  echo "RewindBox Metal RHI: $MELONX_RUNTIME exports an rbx_metal_ symbol" >&2
  exit 1
fi
if grep -Eq 'rbx_spirv_cross' "$TASK_ROOT/dist/melonx/exports.txt"; then
  echo "RewindBox Metal RHI: $MELONX_RUNTIME exports an rbx_spirv_cross symbol" >&2
  exit 1
fi
echo "RewindBox Metal RHI: $MELONX_RUNTIME holds libRewindBoxMetalRhi + SPIRV-Cross, bound inside the image (no rbx_metal_ import or export)"
otool -L "$CORE" > "$TASK_ROOT/dist/melonx/dependencies.txt"
xcrun vtool -show-build "$CORE" > "$TASK_ROOT/dist/melonx/platform.txt"
cp LICENSE.txt "$TASK_ROOT/dist/melonx/MeloNX-LICENSE.txt"
# libopus' and SPIRV-Cross's licences, verbatim from the archives compiled into the Core.
cp "$REWINDBOX_OPUS_ROOT/COPYING" "$TASK_ROOT/dist/melonx/libopus-COPYING.txt"
cp "$REWINDBOX_SPIRV_CROSS_ROOT/LICENSE" "$TASK_ROOT/dist/melonx/spirv-cross-LICENSE.txt"
git archive HEAD | gzip > "$TASK_ROOT/dist/melonx/upstream-source.tar.gz"
python3 - "$TASK_ROOT" "$CORE" <<'PY'
import hashlib, json, os, subprocess, sys
from pathlib import Path
root, core = map(Path, sys.argv[1:])
pin = json.loads((root / 'build-utils/melonx/source.json').read_text())
exports = (root / 'dist/melonx/exports.txt').read_text()
platform = (root / 'dist/melonx/platform.txt').read_text()
runtime = os.environ['MELONX_RUNTIME']
expected_platform = 'IOS' if runtime == 'ios-arm64' else 'IOSSIMULATOR'
assert 'platform ' + expected_platform + '\n' in platform, platform
required = ['initialize', 'main_ryujinx_sdl', 'set_native_window', 'stop_emulation', 'toggle_pause_emulation', 'load_keyset', 'install_firmware', 'installed_firmware_version', 'get_game_info', 'set_gamepad_button_state', 'set_gamepad_stick_axis', 'RegisterCallback', 'neostation_melonx_bootstrap_abi', 'neostation_melonx_initialize', 'neostation_melonx_session_abi', 'neostation_melonx_session_state', 'neostation_melonx_session_error', 'neostation_melonx_prepare', 'neostation_melonx_run', 'neostation_melonx_stop', 'neostation_melonx_cancel_prepared', 'neostation_melonx_pause', 'neostation_melonx_input_abi', 'neostation_melonx_input_attach', 'neostation_melonx_input_detach', 'neostation_melonx_input_button', 'neostation_melonx_input_stick', 'neostation_melonx_input_reset']
required += ['neostation_melonx_library_abi', 'neostation_melonx_content_progress', 'neostation_melonx_cancel_content', 'neostation_melonx_runtime_abi', 'neostation_melonx_configure_native', 'neostation_melonx_configure_jit', 'neostation_melonx_content', 'neostation_melonx_configure_graphics']
required += ['neostation_melonx_diagnostics_abi', 'neostation_melonx_diagnostics', 'neostation_melonx_prepare_jit', 'neostation_melonx_set_aspect_ratio', 'neostation_melonx_memory_offer', 'neostation_melonx_memory_withdraw', 'neostation_melonx_memory_snapshot', 'neostation_melonx_performance_snapshot', 'neostation_melonx_select_moltenvk', 'neostation_melonx_set_present_target_fps', 'neostation_melonx_audio_pacing']
symbols = {line.split()[-1] for line in exports.splitlines() if line.split()}
assert all('_' + name in symbols for name in required), [name for name in required if '_' + name not in symbols]
receipt = dict(source=pin, host=subprocess.check_output(['git', '-C', str(root), 'rev-parse', 'HEAD'], text=True).strip(), size=core.stat().st_size, sha256=hashlib.sha256(core.read_bytes()).hexdigest(), exports=required, status='compiled-not-gameplay-tested')
receipt['adaptations'] = json.loads((root / 'dist/melonx/embedded-inputs.json').read_text())
receipt['libHac'] = json.loads((root / 'dist/melonx/libhac-identity.json').read_text())
receipt['embeddedSessionImplemented'] = True
receipt['embeddedLibraryAbi'] = 2
receipt['embeddedSessionDeviceVerified'] = False
(root / 'dist/melonx/identity.json').write_text(json.dumps(receipt, indent=2) + '\n')
output = root / 'dist/melonx' / runtime
receipt['runtimeIdentifier'] = runtime
(output / 'identity.json').write_text(json.dumps(receipt, indent=2) + '\n')
for name in ['exports.txt', 'dependencies.txt', 'platform.txt']:
    (output / name).write_bytes((root / 'dist/melonx' / name).read_bytes())
PY
done

python3 "$TASK_ROOT/build-utils/melonx/collect_managed_notices.py" "$SOURCE_DIR" "$TASK_ROOT/dist/melonx/managed-notices"
