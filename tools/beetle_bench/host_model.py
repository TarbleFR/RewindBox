#!/usr/bin/env python3
"""host_model.py: parameters of RewindBox's Vulkan -> Metal hand-off, read from the host source.

  host_model.py args   -> rbharness arguments (--direct-formats, --direct-streak, --trim-frames,
                          --host-trim) for the Beetle PSX HW core
  host_model.py show   -> the same, readable

The model in rbharness follows LibretroVulkanRenderer.m (captureDirectInSlot:, recordCopyInSlot:):
- formats HandOffPixelFormat accepts are lent directly (once the core keeps one image per sync
  index for LIBRETRO_VK_DIRECT_STREAK frames) or copied as raw bytes; any other format is first
  blitted into a B8G8R8A8 image;
- the copy resources are released after LIBRETRO_VK_TRIM_DIRECT_FRAMES direct frames only when
  LibretroSession.m sets copyResourcesIdleHandler for the core (a block opened by a condition that
  names `azahar` limits it to Azahar).
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CLASSES = ROOT / 'packages/libretro_internal_bridge/ios/Classes'
VK_HEADER = Path('/usr/include/vulkan/vulkan_core.h')
TWO_BYTE = set()


def vk_formats():
    values = {}
    for m in re.finditer(r'\b(VK_FORMAT_\w+)\s*=\s*(\d+),', VK_HEADER.read_text()):
        values[m.group(1)] = int(m.group(2))
    return values


def handoff_formats(source, function='HandOffPixelFormat'):
    """VK_FORMAT_ names a host function accepts (`case X:` or `format == X`), and those of the
    functions it falls back to."""
    body = source[source.index('static BOOL ' + function + '('):]
    body = body[:body.index('\n}\n')]
    names = re.findall(r'case (VK_FORMAT_\w+):', body) + re.findall(r'format == (VK_FORMAT_\w+)', body)
    # bytes per pixel of the raw copy: 2 for the cases that set *bytesPerPixel = 2
    for block in re.split(r'\n\s*return YES;', body):
        if re.search(r'\*bytesPerPixel = 2;', block):
            TWO_BYTE.update(re.findall(r'case (VK_FORMAT_\w+):', block))
    for callee in re.findall(r'return (\w+PixelFormat)\(format', body):
        names += handoff_formats(source, callee)
    return names


def define(source, name):
    return int(re.search(r'#define ' + name + r'\s+(\d+)', source).group(1))


def enclosing_condition(source, needle):
    """The text of the line opening the innermost block around `needle`."""
    pos = source.index(needle)
    depth = 0
    i = pos
    while i > 0:
        i -= 1
        c = source[i]
        if c == '}':
            depth += 1
        elif c == '{':
            if depth == 0:
                start = source.rfind('\n', 0, i) + 1
                return source[start:i + 1].strip()
            depth -= 1
    return ''


def model(core='mednafen_psx_hw'):
    renderer = (CLASSES / 'LibretroVulkanRenderer.m').read_text()
    session = (CLASSES / 'LibretroSession.m').read_text()
    values = vk_formats()
    copy_names = handoff_formats(renderer)
    # captureDirectInSlot: the function deciding which formats are lent directly.
    capture = renderer[renderer.index('- (BOOL)captureDirectInSlot:'):]
    direct_fn = re.search(r'if \(!(\w+PixelFormat)\(_lastImage', capture).group(1)
    # Formats recordCopyInSlot: copies as 2 bytes per pixel (raw 16-bit copies).
    names = handoff_formats(renderer, direct_fn)
    opener = enclosing_condition(session, '_vulkan.copyResourcesIdleHandler = ^{')
    trim = not re.search(r'\bif\s*\(.*\bazahar\b', opener)
    return {
        'formats': [values[n] for n in names],
        'format_names': names,
        'copy_formats': [values[n] for n in copy_names],
        'copy_2byte_formats': sorted(values[n] for n in TWO_BYTE if n in copy_names),
        'streak': define(renderer, 'LIBRETRO_VK_DIRECT_STREAK'),
        'trim_frames': define(renderer, 'LIBRETRO_VK_TRIM_DIRECT_FRAMES'),
        'trim': trim,
        'trim_condition': opener,
    }


def main():
    m = model()
    if len(sys.argv) > 1 and sys.argv[1] == 'show':
        for k, v in m.items():
            print(f'{k}: {v}')
        return
    print(f"--direct-formats {','.join(str(v) for v in m['formats'])} "
          f"--copy-formats {','.join(str(v) for v in m['copy_formats'])} "
          + (f"--copy-2byte {','.join(str(v) for v in m['copy_2byte_formats'])} " if m['copy_2byte_formats'] else "")
          + f"--direct-streak {m['streak']} "
          f"--trim-frames {m['trim_frames']} --host-trim {int(m['trim'])}")


if __name__ == '__main__':
    main()
