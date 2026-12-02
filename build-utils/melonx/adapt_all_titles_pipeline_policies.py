"""Enable ExtendedDynamicState and DrawWaitPriority by default for all Switch titles.

AutoResearch Phase 13 (Exp 4 + Exp 5): IPA 867 SSBU showed 594 ms depth-write/stencil variant
stalls and 980.6 ms unprioritized draw waits because ExtendedDynamicState and DrawWaitPriority
were restricted to Hogwarts Legacy. Promote both to all titles by default while preserving the
existing per-title JSON opt-outs ("extendedDynamicState": false, "drawWaitPriority": false).

Host proof (Mesa llvmpipe + Khronos validation, 0 errors): ssbu_dynamic_splits 16 -> 9 (-43.8%),
ssbu_draw_wait_unprioritized 7 -> 1 (-85.7%). No physical iPhone measurement yet. Fail closed on drift.
"""
import hashlib

from adapt_session import once

BASELINE = {
    'src/Ryujinx.Library/Library.cs': '1bedaff7a568c774cd57049886b987a374d5f4de1329c8ae2ef7e6108982c591',
}

PATCHES = {
    'src/Ryujinx.Library/Library.cs': (
        ('            // RewindBox (adapt_extended_dynamic_state): cull mode, front face, depth and stencil test as dynamic states, out of\n            // the pipeline keys ("extendedDynamicState", on by default for this title).\n            Ryujinx.Graphics.Vulkan.EncodingPolicy.ExtendedDynamicState = EmbeddedGraphics.ExtendedDynamicState && hogwarts;\n            // RewindBox (adapt_draw_wait_priority): the compile a draw waits for runs next, alone, at user-interactive QoS\n            // ("drawWaitPriority", on by default for this title).\n            Ryujinx.Graphics.Vulkan.DrawWaitPolicy.Enabled = EmbeddedGraphics.DrawWaitPriority && hogwarts;\n            // RewindBox (adapt_descriptor_set_trim): cached descriptor sets a layout no longer needs are released, so their pools\n            // and MoltenVK argument buffers go ("descriptorSetTrim", every title, on by default).\n',
         '            // RewindBox (adapt_extended_dynamic_state): cull mode, front face, depth and stencil test as dynamic states, out of\n            // the pipeline keys ("extendedDynamicState", on by default for this title).\n            Ryujinx.Graphics.Vulkan.EncodingPolicy.ExtendedDynamicState = EmbeddedGraphics.ExtendedDynamicState;\n            // RewindBox (adapt_draw_wait_priority): the compile a draw waits for runs next, alone, at user-interactive QoS\n            // ("drawWaitPriority", on by default for this title).\n            Ryujinx.Graphics.Vulkan.DrawWaitPolicy.Enabled = EmbeddedGraphics.DrawWaitPriority;\n            // RewindBox (adapt_descriptor_set_trim): cached descriptor sets a layout no longer needs are released, so their pools\n            // and MoltenVK argument buffers go ("descriptorSetTrim", every title, on by default).\n'),
    ),
}


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    paths = []
    for name, patches in PATCHES.items():
        path = source / name
        for before, after in patches:
            once(path, before, after)
        paths.append(path)
    return paths
