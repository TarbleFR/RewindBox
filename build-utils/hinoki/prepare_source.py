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


def patch_temp_seg7_diag(source: Path) -> None:
    """TEMPORARY Seg 7 diagnostic probe — remove after IPA 1003 measurement."""
    # 1. SceAppUtil.cpp
    apputil_path = source / 'vita3k' / 'modules' / 'SceAppUtil' / 'SceAppUtil.cpp'
    text = apputil_path.read_text(encoding='utf-8')
    if 'DIAG_SEG7_APPUTIL' not in text:
        decl = (
            '// DIAG_SEG7_APPUTIL (temporary — remove after IPA 1003)\n'
            '#if defined(VITA3K_PLATFORM_IOS)\n'
            'namespace ios {\n'
            'void diag_note_quota(uint32_t has_sfo, uint32_t null_mask, uint32_t quota_kib, uint32_t used_kib);\n'
            'void diag_note_savedata_op(uint32_t op, int32_t rc, uint32_t aux);\n'
            '}\n'
            '#endif\n\n'
        )
        replacements = [
            (
                'EXPORT(int, sceAppUtilSaveDataDataSave, SceAppUtilSaveDataFileSlot *slot, SceAppUtilSaveDataDataSaveItem *files, unsigned int fileNum, SceAppUtilMountPoint *mountPoint, SceSize *requiredSizeKiB) {',
                decl + 'EXPORT(int, sceAppUtilSaveDataDataSave, SceAppUtilSaveDataFileSlot *slot, SceAppUtilSaveDataDataSaveItem *files, unsigned int fileNum, SceAppUtilMountPoint *mountPoint, SceSize *requiredSizeKiB) {',
            ),
            (
                '        fd = open_file(emuenv.io, construct_slotparam_path(slot->id).c_str(), SCE_O_WRONLY | SCE_O_CREAT, emuenv.vita_fs_path, export_name);\n'
                '        write_file(fd, slot_param, sizeof(SceAppUtilSaveDataSlotParam), emuenv.io, export_name);\n'
                '        close_file(emuenv.io, fd, export_name);\n'
                '    }\n'
                '\n'
                '    return 0;',
                '        fd = open_file(emuenv.io, construct_slotparam_path(slot->id).c_str(), SCE_O_WRONLY | SCE_O_CREAT, emuenv.vita_fs_path, export_name);\n'
                '        write_file(fd, slot_param, sizeof(SceAppUtilSaveDataSlotParam), emuenv.io, export_name);\n'
                '        close_file(emuenv.io, fd, export_name);\n'
                '    }\n'
                '\n'
                '#if defined(VITA3K_PLATFORM_IOS)\n'
                '    ios::diag_note_savedata_op(3, 0, fileNum);\n'
                '#endif\n'
                '    return 0;',
            ),
            (
                '    // Quota from SFO\n'
                '    uint64_t savedata_max_size_raw = 0;\n'
                '    if (quotaSizeKiB) {\n'
                '        std::string savedata_max_size;\n'
                '\n'
                '        if (!sfo::get_data_by_key(savedata_max_size, emuenv.sfo_handle, "SAVEDATA_MAX_SIZE"))\n'
                '            savedata_max_size = "0";',
                '    // Quota from SFO\n'
                '    bool sfo_has_max = false;\n'
                '    uint64_t savedata_max_size_raw = 0;\n'
                '    if (quotaSizeKiB) {\n'
                '        std::string savedata_max_size;\n'
                '\n'
                '        sfo_has_max = sfo::get_data_by_key(savedata_max_size, emuenv.sfo_handle, "SAVEDATA_MAX_SIZE");\n'
                '        if (!sfo_has_max)\n'
                '            savedata_max_size = "0";',
            ),
            (
                '        // Clamp used size to quota\n'
                '        if (quotaSizeKiB && (*quotaSizeKiB > 0) && (*usedSizeKiB > *quotaSizeKiB))\n'
                '            *usedSizeKiB = *quotaSizeKiB;\n'
                '    }\n'
                '\n'
                '    return 0;',
                '        // Clamp used size to quota\n'
                '        if (quotaSizeKiB && (*quotaSizeKiB > 0) && (*usedSizeKiB > *quotaSizeKiB))\n'
                '            *usedSizeKiB = *quotaSizeKiB;\n'
                '    }\n'
                '\n'
                '#if defined(VITA3K_PLATFORM_IOS)\n'
                '    ios::diag_note_quota(sfo_has_max ? 1u : 0u, (quotaSizeKiB ? 0u : 1u) | (usedSizeKiB ? 0u : 2u), quotaSizeKiB ? *quotaSizeKiB : 0u, usedSizeKiB ? *usedSizeKiB : 0u);\n'
                '#endif\n'
                '    return 0;',
            ),
            (
                '    const auto fd = open_file(emuenv.io, construct_slotparam_path(slotId).c_str(), SCE_O_WRONLY | SCE_O_CREAT, emuenv.vita_fs_path, export_name);\n'
                '    write_file(fd, param, sizeof(SceAppUtilSaveDataSlotParam), emuenv.io, export_name);\n'
                '    close_file(emuenv.io, fd, export_name);\n'
                '    return 0;',
                '    const auto fd = open_file(emuenv.io, construct_slotparam_path(slotId).c_str(), SCE_O_WRONLY | SCE_O_CREAT, emuenv.vita_fs_path, export_name);\n'
                '    write_file(fd, param, sizeof(SceAppUtilSaveDataSlotParam), emuenv.io, export_name);\n'
                '    close_file(emuenv.io, fd, export_name);\n'
                '#if defined(VITA3K_PLATFORM_IOS)\n'
                '    ios::diag_note_savedata_op(5, 0, slotId);\n'
                '#endif\n'
                '    return 0;',
            ),
            (
                '    const auto fd = open_file(emuenv.io, construct_slotparam_path(slotId).c_str(), SCE_O_RDONLY, emuenv.vita_fs_path, export_name);\n'
                '    if (fd < 0)\n'
                '        return RET_ERROR(SCE_APPUTIL_ERROR_SAVEDATA_SLOT_NOT_FOUND);\n'
                '    read_file(param, emuenv.io, fd, sizeof(SceAppUtilSaveDataSlotParam), export_name);\n'
                '    close_file(emuenv.io, fd, export_name);\n'
                '    param->status = 0;\n'
                '    return 0;',
                '    const auto fd = open_file(emuenv.io, construct_slotparam_path(slotId).c_str(), SCE_O_RDONLY, emuenv.vita_fs_path, export_name);\n'
                '    if (fd < 0) {\n'
                '#if defined(VITA3K_PLATFORM_IOS)\n'
                '        ios::diag_note_savedata_op(1, static_cast<int32_t>(SCE_APPUTIL_ERROR_SAVEDATA_SLOT_NOT_FOUND), slotId);\n'
                '#endif\n'
                '        return RET_ERROR(SCE_APPUTIL_ERROR_SAVEDATA_SLOT_NOT_FOUND);\n'
                '    }\n'
                '    read_file(param, emuenv.io, fd, sizeof(SceAppUtilSaveDataSlotParam), export_name);\n'
                '    close_file(emuenv.io, fd, export_name);\n'
                '    param->status = 0;\n'
                '#if defined(VITA3K_PLATFORM_IOS)\n'
                '    ios::diag_note_savedata_op(1, 0, slotId);\n'
                '#endif\n'
                '    return 0;',
            ),
            (
                '        if (fd > 0)\n'
                '            close_file(emuenv.io, fd, export_name);\n'
                '    }\n'
                '\n'
                '    return 0;',
                '        if (fd > 0)\n'
                '            close_file(emuenv.io, fd, export_name);\n'
                '    }\n'
                '\n'
                '#if defined(VITA3K_PLATFORM_IOS)\n'
                '    ios::diag_note_savedata_op(2, 0, result->hitNum);\n'
                '#endif\n'
                '    return 0;',
            ),
        ]
        for old, new in replacements:
            if text.count(old) != 1:
                raise SystemExit(f'SceAppUtil.cpp [DIAG_SEG7]: anchor not found uniquely: {old[:70]!r}')
            text = text.replace(old, new, 1)
        apputil_path.write_text(text, encoding='utf-8')
        print('[hinoki] patched vita3k/modules/SceAppUtil/SceAppUtil.cpp [DIAG_SEG7_APPUTIL]')

    # 2. SceAppMgrUser.cpp
    mgr_path = source / 'vita3k' / 'modules' / 'SceDriverUser' / 'SceAppMgrUser.cpp'
    mgr_text = mgr_path.read_text(encoding='utf-8')
    if 'DIAG_SEG7_APPMGR' not in mgr_text:
        replacements = [
            (
                'namespace ios {\n'
                'bool volume_capacity(const std::string &path, uint64_t &total, uint64_t &available);\n'
                '}',
                '// DIAG_SEG7_APPMGR (temporary — remove after IPA 1003)\n'
                'namespace ios {\n'
                'bool volume_capacity(const std::string &path, uint64_t &total, uint64_t &available);\n'
                'void diag_note_devinfo(const char *dev, int32_t rc, uint64_t free_b, uint64_t max_b);\n'
                'void diag_note_savedata_op(uint32_t op, int32_t rc, uint32_t aux);\n'
                '}',
            ),
            (
                '    if (device == VitaIoDevice::_INVALID) {\n'
                '        LOG_ERROR("Cannot find device for path: {}", dev);\n'
                '        return RET_ERROR(SCE_ERROR_ERRNO_ENOENT);\n'
                '    }',
                '    if (device == VitaIoDevice::_INVALID) {\n'
                '        LOG_ERROR("Cannot find device for path: {}", dev);\n'
                '#if defined(VITA3K_PLATFORM_IOS)\n'
                '        ios::diag_note_devinfo(dev, static_cast<int32_t>(SCE_ERROR_ERRNO_ENOENT), 0, 0);\n'
                '#endif\n'
                '        return RET_ERROR(SCE_ERROR_ERRNO_ENOENT);\n'
                '    }',
            ),
            (
                '        if (ec) {\n'
                '            LOG_WARN("sceAppMgrGetDevInfo: failed to query space for \'{}\': {}", path.string(), ec.message());\n'
                '            return RET_ERROR(SCE_ERROR_ERRNO_ENOENT);\n'
                '        }',
                '        if (ec) {\n'
                '            LOG_WARN("sceAppMgrGetDevInfo: failed to query space for \'{}\': {}", path.string(), ec.message());\n'
                '#if defined(VITA3K_PLATFORM_IOS)\n'
                '            ios::diag_note_devinfo(dev, static_cast<int32_t>(SCE_ERROR_ERRNO_ENOENT), 0, 0);\n'
                '#endif\n'
                '            return RET_ERROR(SCE_ERROR_ERRNO_ENOENT);\n'
                '        }',
            ),
            (
                '    if (free_size)\n'
                '        *free_size = reported_free;\n'
                '    if (max_size)\n'
                '        *max_size = reported_max;\n'
                '\n'
                '    return 0;',
                '    if (free_size)\n'
                '        *free_size = reported_free;\n'
                '    if (max_size)\n'
                '        *max_size = reported_max;\n'
                '\n'
                '#if defined(VITA3K_PLATFORM_IOS)\n'
                '    ios::diag_note_devinfo(dev, 0, reported_free, reported_max);\n'
                '#endif\n'
                '    return 0;',
            ),
            (
                '            close_file(emuenv.io, fd, export_name);\n'
                '            break;\n'
                '        }\n'
                '    }\n'
                '    return 0;',
                '            close_file(emuenv.io, fd, export_name);\n'
                '            break;\n'
                '        }\n'
                '    }\n'
                '#if defined(VITA3K_PLATFORM_IOS)\n'
                '    ios::diag_note_savedata_op(4, 0, static_cast<uint32_t>(data.get(emuenv.mem)->fileNum));\n'
                '#endif\n'
                '    return 0;',
            ),
        ]
        for old, new in replacements:
            if mgr_text.count(old) != 1:
                raise SystemExit(f'SceAppMgrUser.cpp [DIAG_SEG7]: anchor not found uniquely: {old[:70]!r}')
            mgr_text = mgr_text.replace(old, new, 1)
        mgr_path.write_text(mgr_text, encoding='utf-8')
        print('[hinoki] patched vita3k/modules/SceDriverUser/SceAppMgrUser.cpp [DIAG_SEG7_APPMGR]')

    # 3. SceLibKernel.cpp
    kern_path = source / 'vita3k' / 'modules' / 'SceLibKernel' / 'SceLibKernel.cpp'
    kern_text = kern_path.read_text(encoding='utf-8')
    if 'DIAG_SEG7_KERNEL' not in kern_text:
        replacements = [
            (
                'namespace ios {\n'
                'bool volume_capacity(const std::string &path, uint64_t &total, uint64_t &available);\n'
                '}',
                '// DIAG_SEG7_KERNEL (temporary — remove after IPA 1003)\n'
                'namespace ios {\n'
                'bool volume_capacity(const std::string &path, uint64_t &total, uint64_t &available);\n'
                'void diag_note_devctl(const char *dev, int32_t cmd, int32_t rc, uint64_t free_b, uint64_t max_b);\n'
                '}',
            ),
            (
                '        if (device == VitaIoDevice::_INVALID) {\n'
                '            LOG_ERROR("Cannot find device for path: {}", dev);\n'
                '            return RET_ERROR(SCE_ERROR_ERRNO_ENOENT);\n'
                '        }',
                '        if (device == VitaIoDevice::_INVALID) {\n'
                '            LOG_ERROR("Cannot find device for path: {}", dev);\n'
                '#if defined(VITA3K_PLATFORM_IOS)\n'
                '            ios::diag_note_devctl(dev, cmd, static_cast<int32_t>(SCE_ERROR_ERRNO_ENOENT), 0, 0);\n'
                '#endif\n'
                '            return RET_ERROR(SCE_ERROR_ERRNO_ENOENT);\n'
                '        }',
            ),
            (
                '            if (ec) {\n'
                '                LOG_WARN("sceIoDevctl: failed to query space for \'{}\': {}", path.string(), ec.message());\n'
                '                return RET_ERROR(SCE_ERROR_ERRNO_ENOENT);\n'
                '            }',
                '            if (ec) {\n'
                '                LOG_WARN("sceIoDevctl: failed to query space for \'{}\': {}", path.string(), ec.message());\n'
                '#if defined(VITA3K_PLATFORM_IOS)\n'
                '                ios::diag_note_devctl(dev, cmd, static_cast<int32_t>(SCE_ERROR_ERRNO_ENOENT), 0, 0);\n'
                '#endif\n'
                '                return RET_ERROR(SCE_ERROR_ERRNO_ENOENT);\n'
                '            }',
            ),
            (
                '        ((SceIoDevInfo *)outdata)->max_size = reported_max;\n'
                '        ((SceIoDevInfo *)outdata)->free_size = reported_free;\n'
                '        STUBBED("cluster size = 4096");\n'
                '        ((SceIoDevInfo *)outdata)->cluster_size = 4096;\n'
                '        break;',
                '        ((SceIoDevInfo *)outdata)->max_size = reported_max;\n'
                '        ((SceIoDevInfo *)outdata)->free_size = reported_free;\n'
                '        STUBBED("cluster size = 4096");\n'
                '        ((SceIoDevInfo *)outdata)->cluster_size = 4096;\n'
                '#if defined(VITA3K_PLATFORM_IOS)\n'
                '        ios::diag_note_devctl(dev, cmd, 0, reported_free, reported_max);\n'
                '#endif\n'
                '        break;',
            ),
            (
                '        LOG_WARN("Unhandled case for sceIoDevctl cmd={}", cmd);\n'
                '        assert(false);',
                '        LOG_WARN("Unhandled case for sceIoDevctl cmd={}", cmd);\n'
                '#if defined(VITA3K_PLATFORM_IOS)\n'
                '        ios::diag_note_devctl(dev, cmd, -1, 0, 0);\n'
                '#endif\n'
                '        assert(false);',
            ),
        ]
        for old, new in replacements:
            if kern_text.count(old) != 1:
                raise SystemExit(f'SceLibKernel.cpp [DIAG_SEG7]: anchor not found uniquely: {old[:70]!r}')
            kern_text = kern_text.replace(old, new, 1)
        kern_path.write_text(kern_text, encoding='utf-8')
        print('[hinoki] patched vita3k/modules/SceLibKernel/SceLibKernel.cpp [DIAG_SEG7_KERNEL]')

    # 4. SceCommonDialog.cpp
    dlg_path = source / 'vita3k' / 'modules' / 'SceCommonDialog' / 'SceCommonDialog.cpp'
    dlg_text = dlg_path.read_text(encoding='utf-8')
    if 'DIAG_SEG7_DIALOG' not in dlg_text:
        diag_block = (
            '        {\n'
            '            std::string sfo_max;\n'
            '            const bool has_sfo_max = sfo::get_data_by_key(sfo_max, emuenv.sfo_handle, "SAVEDATA_MAX_SIZE");\n'
            '            std::error_code dir_ec;\n'
            '            const fs::path sd_dir = emuenv.vita_fs_path / "ux0" / emuenv.io.device_paths.savedata0;\n'
            '            const bool sd_exists = fs::is_directory(sd_dir, dir_ec) && !dir_ec;\n'
            '            LOG_WARN("[DIAG-NOSPACE] type={} value_kib={} dispType={} mode={} slot={} savedata=\'{}\' savedata0=\'{}\' dir_exists={} sfo_entries={} sfo_has_max={} sfo_max=\'{}\'",\n'
            '                static_cast<int>(sys_message->sysMsgType), sys_message->value,\n'
            '                static_cast<int>(emuenv.common_dialog.savedata.display_type), static_cast<int>(emuenv.common_dialog.savedata.mode),\n'
            '                sys_message->targetSlot.id, emuenv.io.savedata, emuenv.io.device_paths.savedata0,\n'
            '                sd_exists, emuenv.sfo_handle.entries.size(), has_sfo_max, sfo_max);\n'
            '#if defined(VITA3K_PLATFORM_IOS)\n'
            '            LOG_WARN("[DIAG-NOSPACE-CALLS] {}", ios::diag_format_save_space());\n'
            '#endif\n'
            '        }\n'
        )
        replacements = [
            (
                '#include <packages/functions.h>\n',
                '#include <packages/functions.h>\n#include <packages/sfo.h>\n',
            ),
            (
                'static void handle_sys_message(SceSaveDataDialogSystemMessageParam *sys_message, EmuEnvState &emuenv) {',
                '// DIAG_SEG7_DIALOG (temporary — remove after IPA 1003)\n'
                '#if defined(VITA3K_PLATFORM_IOS)\n'
                'namespace ios {\n'
                'std::string diag_format_save_space();\n'
                '}\n'
                '#endif\n\n'
                'static void handle_sys_message(SceSaveDataDialogSystemMessageParam *sys_message, EmuEnvState &emuenv) {',
            ),
            (
                '    case SCE_SAVEDATA_DIALOG_SYSMSG_TYPE_NOSPACE:\n'
                '        LOG_WARN("SaveDataDialog: game requested SCE_SAVEDATA_DIALOG_SYSMSG_TYPE_NOSPACE");\n',
                '    case SCE_SAVEDATA_DIALOG_SYSMSG_TYPE_NOSPACE:\n'
                '        LOG_WARN("SaveDataDialog: game requested SCE_SAVEDATA_DIALOG_SYSMSG_TYPE_NOSPACE");\n' + diag_block,
            ),
            (
                '    case SCE_SAVEDATA_DIALOG_SYSMSG_TYPE_NOSPACE_CONTINUABLE:\n',
                '    case SCE_SAVEDATA_DIALOG_SYSMSG_TYPE_NOSPACE_CONTINUABLE:\n' + diag_block,
            ),
        ]
        for old, new in replacements:
            if dlg_text.count(old) != 1:
                raise SystemExit(f'SceCommonDialog.cpp [DIAG_SEG7]: anchor not found uniquely: {old[:70]!r}')
            dlg_text = dlg_text.replace(old, new, 1)
        dlg_path.write_text(dlg_text, encoding='utf-8')
        print('[hinoki] patched vita3k/modules/SceCommonDialog/SceCommonDialog.cpp [DIAG_SEG7_DIALOG]')

    # 5. metal/present.mm & metal/scene.mm
    present_path = source / 'vita3k' / 'renderer' / 'src' / 'metal' / 'present.mm'
    present_text = present_path.read_text(encoding='utf-8')
    if 'DIAG_SEG7_METAL' not in present_text:
        old_present = (
            '    id<MTLTexture> source = frame.base\n'
            '        ? impl.surfaces.retrieve_for_presentation(frame.base.address(), frame.pitch, width, height, offset_y) : nil;'
        )
        new_present = (
            old_present + '\n'
            '    // DIAG_SEG7_METAL (temporary — remove after IPA 1003)\n'
            '    if (source && (width != source.width || height != source.height || offset_y != 0)) {\n'
            '        LOG_WARN_ONCE("[DIAG-PRESENT] subrect mismatch: frame={}x{} pitch={} part={}x{} offY={} tex={}x{} res={}",\n'
            '            frame.image_size.x, frame.image_size.y, frame.pitch, width, height, offset_y,\n'
            '            static_cast<uint32_t>(source.width), static_cast<uint32_t>(source.height), state.res_multiplier);\n'
            '    }'
        )
        if present_text.count(old_present) != 1:
            raise SystemExit('metal/present.mm [DIAG_SEG7_METAL]: retrieve_for_presentation anchor not found uniquely')
        present_text = present_text.replace(old_present, new_present, 1)
        present_path.write_text(present_text, encoding='utf-8')
        print('[hinoki] patched vita3k/renderer/src/metal/present.mm [DIAG_SEG7_METAL]')

    scene_path = source / 'vita3k' / 'renderer' / 'src' / 'metal' / 'scene.mm'
    scene_text = scene_path.read_text(encoding='utf-8')
    if 'DIAG_SEG7_METAL' not in scene_text:
        old_scene = (
            '    if (rt->multisample_mode && !color.downscale && color.data) {\n'
            '        // MSAA without downscale: the scene is drawn at twice the size (as the Vulkan renderer does)\n'
            '        rt->width *= 2;\n'
            '        rt->height *= 2;\n'
            '    }'
        )
        new_scene = (
            old_scene + '\n'
            '    // DIAG_SEG7_METAL (temporary — remove after IPA 1003)\n'
            '    if (rt->multisample_mode != 0) {\n'
            '        LOG_INFO_ONCE("[DIAG-MSAA] rt={}x{} msaa={} color={}x{} stride={} downscale={}",\n'
            '            rt->width, rt->height, static_cast<int>(rt->multisample_mode),\n'
            '            color.width, color.height, color.strideInPixels, static_cast<int>(color.downscale));\n'
            '    }'
        )
        if scene_text.count(old_scene) != 1:
            raise SystemExit('metal/scene.mm [DIAG_SEG7_METAL]: multisample_mode anchor not found uniquely')
        scene_text = scene_text.replace(old_scene, new_scene, 1)
        scene_path.write_text(scene_text, encoding='utf-8')
        print('[hinoki] patched vita3k/renderer/src/metal/scene.mm [DIAG_SEG7_METAL]')

    surface_path = source / 'vita3k' / 'renderer' / 'src' / 'metal' / 'surface.mm'
    surface_text = surface_path.read_text(encoding='utf-8')
    if 'DIAG_SEG7_METAL' not in surface_text:
        old_surface = (
            '    const bool whole = start_x == 0 && start_y == 0 && surface.width == width && surface.height == height;\n'
            '    if (whole && surface.texture != current_target)\n'
            '        return view_of(surface, requested, swizzle);'
        )
        new_surface = (
            old_surface + '\n'
            '    // DIAG_SEG7_METAL (temporary — remove after IPA 1003)\n'
            '    if (surface.width != width || surface.height != height) {\n'
            '        LOG_WARN_ONCE("[DIAG-SURFTEX] subrect sample: surf={}x{} (orig={}x{}) tex={}x{} start=({},{}) cur_target={} res={}",\n'
            '            surface.width, surface.height, surface.original_width, surface.original_height,\n'
            '            width, height, start_x, start_y, (surface.texture == current_target) ? 1 : 0, res);\n'
            '    }'
        )
        if surface_text.count(old_surface) != 1:
            raise SystemExit('metal/surface.mm [DIAG_SEG7_METAL]: whole surface anchor not found uniquely')
        surface_text = surface_text.replace(old_surface, new_surface, 1)
        surface_path.write_text(surface_text, encoding='utf-8')
        print('[hinoki] patched vita3k/renderer/src/metal/surface.mm [DIAG_SEG7_METAL]')


def patch_module_parent_vs0_fallback(source: Path) -> None:
    """Fix APFS case-insensitive module lookup and fall back to vs0:sys/external/
    for missing LLE system modules requested under app0:sce_module/ (e.g. libult.suprx
    stripped from Vitamin dumps when games call _sceKernelLoadStartModule directly
    instead of sceSysmoduleLoadModule)."""
    mod_path = source / 'vita3k' / 'modules' / 'module_parent.cpp'
    text = mod_path.read_text(encoding='utf-8')
    if 'NEO_HINOKI_VS0_MODULE_FALLBACK' in text:
        return

    old_block = (
        '    if (emuenv.io.case_isens_find_enabled && !fs::exists(system_path)) {\n'
        '        // Attempt a case-insensitive file search.\n'
        '        const auto original_translated_module_path = translated_module_path;\n'
        '        const auto cached_path = find_in_cache(emuenv.io, string_utils::tolower(translated_module_path.string()));\n'
        '        if (!cached_path.empty()) {\n'
        '            translated_module_path = cached_path;\n'
        '            LOG_TRACE("Found cached filepath at {}", translated_module_path);\n'
        '        } else {\n'
        '            const bool path_found = find_case_isens_path(emuenv.io, device_for_icase, translated_module_path, system_path);\n'
        '            translated_module_path = find_in_cache(emuenv.io, string_utils::tolower(system_path.string()));\n'
        '            if (!translated_module_path.empty() && path_found) {\n'
        '                LOG_TRACE("Found file on case-sensitive filesystem at {}", translated_module_path);\n'
        '                translated_module_path = translated_module_path.string().substr(emuenv.vita_fs_path.string().length());\n'
        '                translated_module_path = translated_module_path.string().substr(translated_module_path.string().find(\'/\') + 1);\n'
        '            } else {\n'
        '                LOG_ERROR("Missing file at {} (target path: {})", original_translated_module_path.string(), module_path);\n'
        '                return SCE_ERROR_ERRNO_ENOENT;\n'
        '            }\n'
        '        }\n'
        '    }'
    )
    new_block = (
        '    // NEO_HINOKI_VS0_MODULE_FALLBACK: fix APFS case-insensitive path strip and\n'
        '    // mirror load_sys_module()\'s vs0:sys/external/ fallback for missing LLE app0:sce_module/*.suprx.\n'
        '    if (emuenv.io.case_isens_find_enabled && !fs::exists(system_path)) {\n'
        '        // Attempt a case-insensitive file search.\n'
        '        const auto original_translated_module_path = translated_module_path;\n'
        '        fs::path resolved_system_path = find_in_cache(emuenv.io, string_utils::tolower(system_path.string()));\n'
        '        if (resolved_system_path.empty()) {\n'
        '            const bool path_found = find_case_isens_path(emuenv.io, device_for_icase, translated_module_path, system_path);\n'
        '            if (path_found)\n'
        '                resolved_system_path = find_in_cache(emuenv.io, string_utils::tolower(system_path.string()));\n'
        '        }\n'
        '        if (!resolved_system_path.empty()) {\n'
        '            LOG_TRACE("Found file on case-sensitive filesystem at {}", resolved_system_path);\n'
        '            const std::string full = resolved_system_path.string();\n'
        '            const std::string root_str = emuenv.vita_fs_path.string();\n'
        '            if (full.size() > root_str.size()) {\n'
        '                std::string rel = full.substr(root_str.size());\n'
        '                while (!rel.empty() && rel.front() == \'/\')\n'
        '                    rel.erase(rel.begin());\n'
        '                const auto dev_sep = rel.find(\'/\');\n'
        '                if (dev_sep != std::string::npos)\n'
        '                    rel = rel.substr(dev_sep + 1);\n'
        '                translated_module_path = rel;\n'
        '            }\n'
        '        } else {\n'
        '            if (device_for_icase == VitaIoDevice::app0) {\n'
        '                const std::string lower_mod = string_utils::tolower(module_path);\n'
        '                if (lower_mod.find("sce_module/") != std::string::npos) {\n'
        '                    const std::string raw_name = fs::path(module_path).filename().string();\n'
        '                    const std::string lower_name = string_utils::tolower(raw_name);\n'
        '                    const std::string candidates[2] = { raw_name, lower_name };\n'
        '                    for (const std::string &cand : candidates) {\n'
        '                        if (cand.empty())\n'
        '                            continue;\n'
        '                        const std::string stem = fs::path(cand).stem().string();\n'
        '                        if (!is_lle_module(stem, emuenv))\n'
        '                            continue;\n'
        '                        std::error_code vs0_ec;\n'
        '                        const fs::path vs0_candidate = emuenv.vita_fs_path / "vs0" / "sys" / "external" / cand;\n'
        '                        if (fs::is_regular_file(vs0_candidate, vs0_ec)) {\n'
        '                            const std::string fallback_path = "vs0:sys/external/" + cand;\n'
        '                            LOG_WARN("Missing app module \'{}\', falling back to firmware module \'{}\'", module_path, fallback_path);\n'
        '                            return load_module(emuenv, fallback_path);\n'
        '                        }\n'
        '                    }\n'
        '                }\n'
        '            }\n'
        '            LOG_ERROR("Missing file at {} (target path: {})", original_translated_module_path.string(), module_path);\n'
        '            return SCE_ERROR_ERRNO_ENOENT;\n'
        '        }\n'
        '    }'
    )
    if text.count(old_block) != 1:
        raise SystemExit('module_parent.cpp: case_isens_find_enabled block not found uniquely')
    text = text.replace(old_block, new_block, 1)
    mod_path.write_text(text, encoding='utf-8')
    print('[hinoki] patched vita3k/modules/module_parent.cpp (vs0 LLE fallback + APFS path strip)')


def patch_pup_typecount(source: Path) -> None:
    """Reset PUP chunk counter per extract_pup_files() call and zero-pad to 4 digits
    so importing 3+ .PUP files in one app session never sorts *-100.pkg before *-99.pkg."""
    pup_path = source / 'vita3k' / 'packages' / 'src' / 'pup.cpp'
    text = pup_path.read_text(encoding='utf-8')
    if 'NEO_HINOKI_PUP_TYPECOUNT' in text:
        return

    old_fn = (
        'static std::string make_filename(unsigned char *hdr, int64_t filetype) {\n'
        '    uint32_t magic = 0;\n'
        '    uint32_t version = 0;\n'
        '    uint32_t flags = 0;\n'
        '    uint32_t moffs = 0;\n'
        '    uint64_t metaoffs = 0;\n'
        '    memcpy(&magic, &hdr[0], 4);\n'
        '    memcpy(&version, &hdr[4], 4);\n'
        '    memcpy(&flags, &hdr[8], 4);\n'
        '    memcpy(&moffs, &hdr[12], 4);\n'
        '    memcpy(&metaoffs, &hdr[16], 8);\n'
        '\n'
        '    if (magic == SCE_MAGIC && version == 3 && flags == 0x30040) {\n'
        '        std::vector meta = std::vector<unsigned char>(&hdr[0] + metaoffs, &hdr[0] + (HEADER_LENGTH - metaoffs));\n'
        '        unsigned char t = 0;\n'
        '        memcpy(&t, &meta[4], 1);\n'
        '\n'
        '        static int typecount = 0;\n'
        '\n'
        '        if (t < 0x1C) { // 0x1C is the file separator\n'
        '            std::string name = fmt::format("{}-{:0>2}.pkg", FSTYPE[t], typecount);\n'
        '            typecount++;\n'
        '            return name;\n'
        '        }\n'
        '    }\n'
        '    return fmt::format("unknown-0x{:X}.pkg", filetype);\n'
        '}'
    )
    new_fn = (
        '// NEO_HINOKI_PUP_TYPECOUNT: reset per-PUP chunk counter and pad to 4 digits.\n'
        'static std::string make_filename(unsigned char *hdr, int64_t filetype, int &typecount) {\n'
        '    uint32_t magic = 0;\n'
        '    uint32_t version = 0;\n'
        '    uint32_t flags = 0;\n'
        '    uint32_t moffs = 0;\n'
        '    uint64_t metaoffs = 0;\n'
        '    memcpy(&magic, &hdr[0], 4);\n'
        '    memcpy(&version, &hdr[4], 4);\n'
        '    memcpy(&flags, &hdr[8], 4);\n'
        '    memcpy(&moffs, &hdr[12], 4);\n'
        '    memcpy(&metaoffs, &hdr[16], 8);\n'
        '\n'
        '    if (magic == SCE_MAGIC && version == 3 && flags == 0x30040) {\n'
        '        std::vector meta = std::vector<unsigned char>(&hdr[0] + metaoffs, &hdr[0] + (HEADER_LENGTH - metaoffs));\n'
        '        unsigned char t = 0;\n'
        '        memcpy(&t, &meta[4], 1);\n'
        '\n'
        '        if (t < 0x1C) { // 0x1C is the file separator\n'
        '            std::string name = fmt::format("{}-{:0>4}.pkg", FSTYPE[t], typecount);\n'
        '            typecount++;\n'
        '            return name;\n'
        '        }\n'
        '    }\n'
        '    return fmt::format("unknown-0x{:X}.pkg", filetype);\n'
        '}'
    )
    if text.count(old_fn) != 1:
        raise SystemExit('pup.cpp: make_filename block not found uniquely')
    text = text.replace(old_fn, new_fn, 1)

    old_loop = (
        '    for (uint32_t x = 0; x < cnt; x++) {'
    )
    new_loop = (
        '    int typecount = 0;\n'
        '    for (uint32_t x = 0; x < cnt; x++) {'
    )
    if text.count(old_loop) != 1:
        raise SystemExit('pup.cpp: extract_pup_files loop anchor not found uniquely')
    text = text.replace(old_loop, new_loop, 1)

    old_call = '            filename = make_filename(reinterpret_cast<unsigned char *>(hdr), filetype);'
    new_call = '            filename = make_filename(reinterpret_cast<unsigned char *>(hdr), filetype, typecount);'
    if text.count(old_call) != 1:
        raise SystemExit('pup.cpp: make_filename call anchor not found uniquely')
    text = text.replace(old_call, new_call, 1)

    pup_path.write_text(text, encoding='utf-8')
    print('[hinoki] patched vita3k/packages/src/pup.cpp (reset typecount + 4-digit padding)')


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
    patch_temp_seg7_diag(source)
    patch_module_parent_vs0_fallback(source)
    patch_pup_typecount(source)
    print(f'[hinoki] prepared {expected}')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
