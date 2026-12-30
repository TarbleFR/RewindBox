#!/usr/bin/env python3
"""Prepares the pinned oledz-i/Hinoki checkout with RewindBox's minimal Core patch."""
from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SOURCE_JSON = ROOT / 'build-utils' / 'hinoki' / 'source.json'
PATCH = ROOT / 'build-utils' / 'hinoki' / 'rewindbox-core.patch'


def run(args: list[str], cwd: Path, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(args, cwd=cwd, check=check, capture_output=True, text=True)


def patch_root_cmake(source: Path) -> None:
    path = source / 'CMakeLists.txt'
    text = path.read_text(encoding='utf-8')
    marker = 'if(NOT CMAKE_OSX_DEPLOYMENT_TARGET)\n\t\tset(CMAKE_OSX_DEPLOYMENT_TARGET 15.0)\n\tendif()'
    if marker in text:
        return
    old = '\tset(CMAKE_OSX_DEPLOYMENT_TARGET 15.0)'
    new = (
        '\tif(NOT CMAKE_OSX_DEPLOYMENT_TARGET)\n'
        '\t\tset(CMAKE_OSX_DEPLOYMENT_TARGET 15.0)\n'
        '\tendif()'
    )
    if text.count(old) != 1:
        raise SystemExit('CMakeLists.txt: CMAKE_OSX_DEPLOYMENT_TARGET 15.0 anchor not found uniquely')
    text = text.replace(old, new, 1)
    path.write_text(text, encoding='utf-8')
    print('[hinoki] patched CMakeLists.txt')


def patch_vita3k_cmake(source: Path) -> None:
    path = source / 'vita3k' / 'CMakeLists.txt'
    text = path.read_text(encoding='utf-8')
    if 'NEO_HINOKI_EMBEDDED_CORE' in text:
        return
    old_target = 'elseif(IOS)\n\tinclude(${CMAKE_CURRENT_SOURCE_DIR}/ios/ios_target.cmake)'
    new_target = (
        'elseif(NEO_HINOKI_EMBEDDED_CORE)\n'
        '\tinclude("${NEO_HINOKI_TARGET_CMAKE}")\n'
        'elseif(IOS)\n'
        '\tinclude(${CMAKE_CURRENT_SOURCE_DIR}/ios/ios_target.cmake)'
    )
    if text.count(old_target) != 1:
        raise SystemExit('vita3k/CMakeLists.txt: ios_target.cmake anchor not found uniquely')
    text = text.replace(old_target, new_target, 1)

    old_link = 'target_link_libraries(vita3k PRIVATE app audio compat config ctrl dialog display ime lang gdbstub gxm io miniz modules motion packages patch renderer sdl-frontend shader touch util psvpfsparser)'
    new_link = f'if(NOT NEO_HINOKI_EMBEDDED_CORE)\n{old_link}\nendif()'
    if text.count(old_link) != 1:
        raise SystemExit('vita3k/CMakeLists.txt: target_link_libraries(vita3k) anchor not found uniquely')
    text = text.replace(old_link, new_link, 1)

    old_out = 'set_target_properties(vita3k PROPERTIES OUTPUT_NAME Vita3K)'
    new_out = f'if(NOT NEO_HINOKI_EMBEDDED_CORE)\n{old_out}'
    if text.count(old_out) != 1:
        raise SystemExit('vita3k/CMakeLists.txt: OUTPUT_NAME Vita3K anchor not found uniquely')
    text = text.replace(old_out, new_out, 1)

    old_bundle = 'if(IOS)\n\tinclude(${CMAKE_CURRENT_SOURCE_DIR}/ios/ios_bundle.cmake)'
    new_bundle = (
        'if(NEO_HINOKI_EMBEDDED_CORE)\n'
        '\t# Handled by NEO_HINOKI_TARGET_CMAKE\n'
        'elseif(IOS)\n'
        '\tinclude(${CMAKE_CURRENT_SOURCE_DIR}/ios/ios_bundle.cmake)'
    )
    if text.count(old_bundle) != 1:
        raise SystemExit('vita3k/CMakeLists.txt: ios_bundle.cmake anchor not found uniquely')
    text = text.replace(old_bundle, new_bundle, 1)

    text = text.rstrip('\n') + '\nendif()\n'
    path.write_text(text, encoding='utf-8')
    print('[hinoki] patched vita3k/CMakeLists.txt')


def patch_metal_present(source: Path) -> None:
    path = source / 'vita3k' / 'renderer' / 'src' / 'metal' / 'present.mm'
    text = path.read_text(encoding='utf-8')
    if 'NeoHinokiNotifyGuestSwap' in text:
        return
    ns_anchor = 'namespace renderer::metal {'
    decl = (
        '#ifdef NEO_HINOKI_EMBEDDED_CORE\n'
        'extern "C" void NeoHinokiNotifyGuestSwap(void) __attribute__((weak));\n'
        '#endif\n\n'
    )
    if text.count(ns_anchor) != 1:
        raise SystemExit('metal/present.mm: namespace renderer::metal anchor not found uniquely')
    text = text.replace(ns_anchor, decl + ns_anchor, 1)

    anchor = '            if (after > 0.0)\n                [copy presentDrawable:drawable afterMinimumDuration:after];'
    hook = (
        '#ifdef NEO_HINOKI_EMBEDDED_CORE\n'
        '            if (!synthetic && !generated && ::NeoHinokiNotifyGuestSwap)\n'
        '                ::NeoHinokiNotifyGuestSwap();\n'
        '#endif\n'
    )
    if text.count(anchor) != 1:
        raise SystemExit('metal/present.mm: presentDrawable anchor not found uniquely')
    text = text.replace(anchor, hook + anchor, 1)
    path.write_text(text, encoding='utf-8')
    print('[hinoki] patched vita3k/renderer/src/metal/present.mm')


def patch_savedata_quota(source: Path) -> None:
    app_util_path = source / 'vita3k' / 'modules' / 'SceAppUtil' / 'SceAppUtil.cpp'
    text = app_util_path.read_text(encoding='utf-8')
    marker = 'DEFAULT_SAVEDATA_QUOTA_KIB'
    if marker not in text:
        old = (
            '    // Quota from SFO\n'
            '    if (quotaSizeKiB) {\n'
            '        std::string savedata_max_size;\n'
            '\n'
            '        if (!sfo::get_data_by_key(savedata_max_size, emuenv.sfo_handle, "SAVEDATA_MAX_SIZE"))\n'
            '            savedata_max_size = "0";\n'
            '\n'
            '        *quotaSizeKiB = static_cast<SceSize>(std::strtoul(savedata_max_size.c_str(), nullptr, 10));\n'
            '    }'
        )
        new = (
            '    // Quota from SFO\n'
            '    uint64_t savedata_max_size_raw = 0;\n'
            '    if (quotaSizeKiB) {\n'
            '        std::string savedata_max_size;\n'
            '\n'
            '        if (!sfo::get_data_by_key(savedata_max_size, emuenv.sfo_handle, "SAVEDATA_MAX_SIZE"))\n'
            '            savedata_max_size = "0";\n'
            '\n'
            '        savedata_max_size_raw = std::strtoull(savedata_max_size.c_str(), nullptr, 10);\n'
            '        // Early PS Vita titles and some dumps omit SAVEDATA_MAX_SIZE or store 0.\n'
            '        // Returning 0 makes quota - used == 0 and triggers a deadlocked NOSPACE dialog.\n'
            '        constexpr SceSize DEFAULT_SAVEDATA_QUOTA_KIB = 64 * 1024;\n'
            '        if (savedata_max_size_raw == 0) {\n'
            '            *quotaSizeKiB = DEFAULT_SAVEDATA_QUOTA_KIB;\n'
            '            LOG_INFO_ONCE("sceAppUtilSaveDataGetQuota: SAVEDATA_MAX_SIZE missing/0, using default {} KiB", DEFAULT_SAVEDATA_QUOTA_KIB);\n'
            '        } else {\n'
            '            *quotaSizeKiB = static_cast<SceSize>(savedata_max_size_raw);\n'
            '        }\n'
            '    }'
        )
        if text.count(old) != 1:
            raise SystemExit('SceAppUtil.cpp: sceAppUtilSaveDataGetQuota anchor not found uniquely')
        text = text.replace(old, new, 1)
        app_util_path.write_text(text, encoding='utf-8')
        print('[hinoki] patched vita3k/modules/SceAppUtil/SceAppUtil.cpp')

    io_path = source / 'vita3k' / 'io' / 'src' / 'io.cpp'
    io_text = io_path.read_text(encoding='utf-8')
    io_marker = 'if (!fs::is_directory(emuenv_path, ec) || ec)'
    if io_marker not in io_text:
        old_io = (
            '    SceSize total_size = 0;\n'
            '    for (const auto &entry : fs::recursive_directory_iterator(emuenv_path)) {\n'
            '        if (fs::is_regular_file(entry.path()))\n'
            '            total_size += fs::file_size(entry.path());\n'
            '    }\n'
            '\n'
            '    return total_size;'
        )
        new_io = (
            '    std::error_code ec;\n'
            '    if (!fs::is_directory(emuenv_path, ec) || ec)\n'
            '        return 0;\n'
            '\n'
            '    SceSize total_size = 0;\n'
            '    const fs::recursive_directory_iterator end;\n'
            '    for (fs::recursive_directory_iterator it(emuenv_path, ec); !ec && it != end; it.increment(ec)) {\n'
            '        std::error_code entry_ec;\n'
            '        if (fs::is_regular_file(it->path(), entry_ec) && !entry_ec) {\n'
            '            const auto sz = fs::file_size(it->path(), entry_ec);\n'
            '            if (!entry_ec)\n'
            '                total_size += static_cast<SceSize>(sz);\n'
            '        }\n'
            '    }\n'
            '\n'
            '    return total_size;'
        )
        if io_text.count(old_io) != 1:
            raise SystemExit('io.cpp: get_directory_used_size anchor not found uniquely')
        io_text = io_text.replace(old_io, new_io, 1)
        io_path.write_text(io_text, encoding='utf-8')
        print('[hinoki] patched vita3k/io/src/io.cpp')


def patch_dev_free_space(source: Path) -> None:
    fwd_decl = (
        '#if defined(VITA3K_PLATFORM_IOS)\n'
        'namespace ios {\n'
        'bool volume_capacity(const std::string &path, uint64_t &total, uint64_t &available);\n'
        '}\n'
        '#endif\n\n'
    )

    mgr_path = source / 'vita3k' / 'modules' / 'SceDriverUser' / 'SceAppMgrUser.cpp'
    mgr_text = mgr_path.read_text(encoding='utf-8')
    marker = 'MAX_VITA_REPORTED_BYTES'
    if marker not in mgr_text:
        fn_anchor = 'EXPORT(int, sceAppMgrGetDevInfo, const char *dev, uint64_t *max_size, uint64_t *free_size) {'
        if mgr_text.count(fn_anchor) != 1:
            raise SystemExit('SceAppMgrUser.cpp: sceAppMgrGetDevInfo header not found uniquely')
        mgr_text = mgr_text.replace(fn_anchor, fwd_decl + fn_anchor, 1)

        old_mgr = (
            '    fs::path dev_path = boost::describe::enum_to_string(device, "");\n'
            '    fs::path path = emuenv.vita_fs_path / dev_path;\n'
            '    fs::space_info space = fs::space(path);\n'
            '\n'
            '    // TODO: Use free or available?\n'
            '    // free = free space available on the whole partition\n'
            '    // available = free space available to a non-privileged process\n'
            '    // Using available in case the drive is nearly full and the game tries to write since available will always be smaller\n'
            '    *free_size = space.available;\n'
            '    *max_size = space.capacity;'
        )
        new_mgr = (
            '    fs::path dev_path = boost::describe::enum_to_string(device, "");\n'
            '    if (device == VitaIoDevice::savedata0 || device == VitaIoDevice::savedata1\n'
            '        || device == VitaIoDevice::app0 || device == VitaIoDevice::addcont0) {\n'
            '        dev_path = "ux0";\n'
            '    }\n'
            '    fs::path path = emuenv.vita_fs_path / dev_path;\n'
            '    std::error_code exists_ec;\n'
            '    if (!fs::exists(path, exists_ec) || exists_ec)\n'
            '        path = emuenv.vita_fs_path;\n'
            '\n'
            '    uint64_t total_bytes = 0;\n'
            '    uint64_t avail_bytes = 0;\n'
            '    bool got_space = false;\n'
            '#if defined(VITA3K_PLATFORM_IOS)\n'
            '    got_space = ios::volume_capacity(path.string(), total_bytes, avail_bytes);\n'
            '#endif\n'
            '    if (!got_space) {\n'
            '        std::error_code ec;\n'
            '        const fs::space_info space = fs::space(path, ec);\n'
            '        if (ec) {\n'
            '            LOG_WARN("sceAppMgrGetDevInfo: failed to query space for \'{}\': {}", path.string(), ec.message());\n'
            '            return RET_ERROR(SCE_ERROR_ERRNO_ENOENT);\n'
            '        }\n'
            '        total_bytes = space.capacity;\n'
            '        avail_bytes = space.available;\n'
            '    }\n'
            '\n'
            '    constexpr uint64_t MAX_VITA_REPORTED_BYTES = 0x7FFF0000ULL;\n'
            '    const uint64_t reported_max = (total_bytes > MAX_VITA_REPORTED_BYTES) ? MAX_VITA_REPORTED_BYTES : total_bytes;\n'
            '    const uint64_t reported_free = (avail_bytes > reported_max) ? reported_max : avail_bytes;\n'
            '    LOG_INFO_ONCE("sceAppMgrGetDevInfo: dev={} free={} max={} (raw free={} max={})", dev, reported_free, reported_max, avail_bytes, total_bytes);\n'
            '\n'
            '    if (free_size)\n'
            '        *free_size = reported_free;\n'
            '    if (max_size)\n'
            '        *max_size = reported_max;'
        )
        if mgr_text.count(old_mgr) != 1:
            raise SystemExit('SceAppMgrUser.cpp: sceAppMgrGetDevInfo body not found uniquely')
        mgr_text = mgr_text.replace(old_mgr, new_mgr, 1)
        mgr_path.write_text(mgr_text, encoding='utf-8')
        print('[hinoki] patched vita3k/modules/SceDriverUser/SceAppMgrUser.cpp')

    kern_path = source / 'vita3k' / 'modules' / 'SceLibKernel' / 'SceLibKernel.cpp'
    kern_text = kern_path.read_text(encoding='utf-8')
    if marker not in kern_text:
        fn_anchor = 'EXPORT(int, sceIoDevctl, const char *dev, SceInt cmd, const void *indata, SceSize inlen, void *outdata, SceSize outlen) {'
        if kern_text.count(fn_anchor) != 1:
            raise SystemExit('SceLibKernel.cpp: sceIoDevctl header not found uniquely')
        kern_text = kern_text.replace(fn_anchor, fwd_decl + fn_anchor, 1)

        old_kern = (
            '        fs::path dev_path = boost::describe::enum_to_string(device, "");\n'
            '        fs::path path = emuenv.vita_fs_path / dev_path;\n'
            '        fs::space_info space = fs::space(path);\n'
            '\n'
            '        ((SceIoDevInfo *)outdata)->max_size = space.capacity;\n'
            '        ((SceIoDevInfo *)outdata)->free_size = space.available;'
        )
        new_kern = (
            '        fs::path dev_path = boost::describe::enum_to_string(device, "");\n'
            '        if (device == VitaIoDevice::savedata0 || device == VitaIoDevice::savedata1\n'
            '            || device == VitaIoDevice::app0 || device == VitaIoDevice::addcont0) {\n'
            '            dev_path = "ux0";\n'
            '        }\n'
            '        fs::path path = emuenv.vita_fs_path / dev_path;\n'
            '        std::error_code exists_ec;\n'
            '        if (!fs::exists(path, exists_ec) || exists_ec)\n'
            '            path = emuenv.vita_fs_path;\n'
            '\n'
            '        uint64_t total_bytes = 0;\n'
            '        uint64_t avail_bytes = 0;\n'
            '        bool got_space = false;\n'
            '#if defined(VITA3K_PLATFORM_IOS)\n'
            '        got_space = ios::volume_capacity(path.string(), total_bytes, avail_bytes);\n'
            '#endif\n'
            '        if (!got_space) {\n'
            '            std::error_code ec;\n'
            '            const fs::space_info space = fs::space(path, ec);\n'
            '            if (ec) {\n'
            '                LOG_WARN("sceIoDevctl: failed to query space for \'{}\': {}", path.string(), ec.message());\n'
            '                return RET_ERROR(SCE_ERROR_ERRNO_ENOENT);\n'
            '            }\n'
            '            total_bytes = space.capacity;\n'
            '            avail_bytes = space.available;\n'
            '        }\n'
            '\n'
            '        constexpr uint64_t MAX_VITA_REPORTED_BYTES = 0x7FFF0000ULL;\n'
            '        const uint64_t reported_max = (total_bytes > MAX_VITA_REPORTED_BYTES) ? MAX_VITA_REPORTED_BYTES : total_bytes;\n'
            '        const uint64_t reported_free = (avail_bytes > reported_max) ? reported_max : avail_bytes;\n'
            '        LOG_INFO_ONCE("sceIoDevctl(12289): dev={} free={} max={} (raw free={} max={})", dev, reported_free, reported_max, avail_bytes, total_bytes);\n'
            '\n'
            '        ((SceIoDevInfo *)outdata)->max_size = reported_max;\n'
            '        ((SceIoDevInfo *)outdata)->free_size = reported_free;'
        )
        if kern_text.count(old_kern) != 1:
            raise SystemExit('SceLibKernel.cpp: sceIoDevctl(12289) body not found uniquely')
        kern_text = kern_text.replace(old_kern, new_kern, 1)
        kern_path.write_text(kern_text, encoding='utf-8')
        print('[hinoki] patched vita3k/modules/SceLibKernel/SceLibKernel.cpp')


def patch_savedata_nospace_log(source: Path) -> None:
    path = source / 'vita3k' / 'modules' / 'SceCommonDialog' / 'SceCommonDialog.cpp'
    text = path.read_text(encoding='utf-8')
    marker = 'SaveDataDialog: game requested SCE_SAVEDATA_DIALOG_SYSMSG_TYPE_NOSPACE'
    if marker in text:
        return
    old = (
        '    case SCE_SAVEDATA_DIALOG_SYSMSG_TYPE_NOSPACE:\n'
        '        emuenv.common_dialog.savedata.msg = fmt::format(fmt::runtime(lang::get(lang::str::not_free_space)), "8000 KB");'
    )
    new = (
        '    case SCE_SAVEDATA_DIALOG_SYSMSG_TYPE_NOSPACE:\n'
        '        LOG_WARN("SaveDataDialog: game requested SCE_SAVEDATA_DIALOG_SYSMSG_TYPE_NOSPACE");\n'
        '        emuenv.common_dialog.savedata.msg = fmt::format(fmt::runtime(lang::get(lang::str::not_free_space)), "8000 KB");'
    )
    if text.count(old) != 1:
        raise SystemExit('SceCommonDialog.cpp: SCE_SAVEDATA_DIALOG_SYSMSG_TYPE_NOSPACE anchor not found uniquely')
    text = text.replace(old, new, 1)
    path.write_text(text, encoding='utf-8')
    print('[hinoki] patched vita3k/modules/SceCommonDialog/SceCommonDialog.cpp')


def main() -> int:
    if len(sys.argv) != 2:
        raise SystemExit('Usage: prepare_source.py <hinoki-checkout>')
    source = Path(sys.argv[1]).resolve()
    pin = json.loads(SOURCE_JSON.read_text(encoding='utf-8'))
    expected = pin['revision']
    head = run(['git', 'rev-parse', 'HEAD'], cwd=source).stdout.strip()
    if head != expected:
        raise SystemExit(f'Hinoki checkout is at {head}, expected pinned {expected}')
    patch_root_cmake(source)
    patch_vita3k_cmake(source)
    patch_metal_present(source)
    patch_savedata_quota(source)
    patch_dev_free_space(source)
    patch_savedata_nospace_log(source)
    print(f'[hinoki] prepared {expected}')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
