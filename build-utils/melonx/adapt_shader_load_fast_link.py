"""Parallelize Vulkan SPIR-V module creation and short-circuit published CheckProgramLink status.

AutoResearch Phase 13 (Exp 20): BackgroundCompilationScheduler._shaderQueue ran pure SPIR-V
vkCreateShaderModule calls on 1 BelowNormal thread (A18 Pro 6 cores), while ParallelDiskCacheLoader
used an OpenGL NVIDIA window of 6 and synchronous InvokeCommand() CheckProgramLink calls (IPA 867:
4.08 s on SSBU, 1.46 s on Hogwarts). Use 2..4 Normal workers for _shaderQueue (leaving Metal PSO
_pipelineQueue untouched), return published final link status without InvokeCommand in
ThreadedProgram.CheckProgramLink, use PeekLinkStatus in CheckCompilation, raise ProgramQueue
MaxConcurrentCompilations to 32, and use a bounded 16..32 Vulkan validation window.

Host proof (Mesa llvmpipe + Khronos validation, 0 errors): 600 real SPIR-V programs via
ThreadedRenderer + ProgramQueue: 217.97 -> 107.97 ms (-50.5%), 600/600 linked cleanly. No physical
iPhone measurement yet. Fail closed on drift.
"""
import hashlib

from adapt_session import once

BASELINE = {
    'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs': '527bf76adb825824fc7f8f004b2bcd552927cc190386c054ec6c706be5cc8766',
    'src/Ryujinx.Graphics.GAL/Multithreading/Resources/ThreadedProgram.cs': '9e4249e32452891484c46f1f79ba9878a4e45f8f70cd38706d86870056fd20e7',
    'src/Ryujinx.Graphics.GAL/Multithreading/Resources/ProgramQueue.cs': 'ad38c0ff9e1e4b2a959d183b4919bd376c45c4d055dd3aec1e5e06b5303fe851',
    'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/ParallelDiskCacheLoader.cs': 'be43b041459f3c51f2e379f242c9320fcf6ecabcefd5501affadf392389a8a69',
}

PATCHES = {
    'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs': (
        ('        {\n            _pipelineCacheManager = pipelineCacheManager;\n            _shaderQueue = new("Shader", GetBackgroundCompileThreadCount());\n            // RewindBox (adapt_adaptive_compile_worker): as many background workers as the cache manager has worker caches\n            // for (its demand thread has the last one); the one beyond the default count is the adaptive worker.\n',
         '        {\n            _pipelineCacheManager = pipelineCacheManager;\n            // RewindBox (adapt_shader_load_fast_link): _shaderQueue only parses SPIR-V via vkCreateShaderModule (no Metal PSO compile).\n            int shaderWorkers = Math.Clamp(Environment.ProcessorCount / 2, 2, 4);\n            _shaderQueue = new("Shader", shaderWorkers, workerPriority: ThreadPriority.Normal);\n            // RewindBox (adapt_adaptive_compile_worker): as many background workers as the cache manager has worker caches\n            // for (its demand thread has the last one); the one beyond the default count is the adaptive worker.\n'),
        ('            }\n\n            public WorkerQueue(string name, int workerCount, bool adaptive = false)\n            {\n                _name = name;\n',
         '            }\n\n            public WorkerQueue(string name, int workerCount, bool adaptive = false, ThreadPriority workerPriority = ThreadPriority.BelowNormal)\n            {\n                _name = name;\n'),
        ('                        IsBackground = true,\n                        Name = $"Vulkan {name} Compile {index}",\n                        Priority = ThreadPriority.BelowNormal,\n                    };\n                }\n',
         '                        IsBackground = true,\n                        Name = $"Vulkan {name} Compile {index}",\n                        Priority = workerPriority,\n                    };\n                }\n'),
    ),
    'src/Ryujinx.Graphics.GAL/Multithreading/Resources/ThreadedProgram.cs': (
        ('        public unsafe ProgramLinkStatus CheckProgramLink(bool blocking)\n        {\n            ResultBox<ProgramLinkStatus> box = new();\n            _renderer.New<ProgramCheckLinkCommand>()->Set(Ref(this), blocking, Ref(box));\n',
         '        public unsafe ProgramLinkStatus CheckProgramLink(bool blocking)\n        {\n            // RewindBox (adapt_shader_load_fast_link): return published final link status without stalling on InvokeCommand.\n            ProgramLinkStatus published = (ProgramLinkStatus)Volatile.Read(ref _publishedLinkStatus);\n\n            if (published != ProgramLinkStatus.Incomplete)\n            {\n                return published;\n            }\n\n            ResultBox<ProgramLinkStatus> box = new();\n            _renderer.New<ProgramCheckLinkCommand>()->Set(Ref(this), blocking, Ref(box));\n'),
    ),
    'src/Ryujinx.Graphics.GAL/Multithreading/Resources/ProgramQueue.cs': (
        ('    class ProgramQueue\n    {\n        private const int MaxConcurrentCompilations = 8;\n\n        private readonly IRenderer _renderer;\n',
         '    class ProgramQueue\n    {\n        private const int MaxConcurrentCompilations = 32; // RewindBox (adapt_shader_load_fast_link)\n\n        private readonly IRenderer _renderer;\n'),
    ),
    'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/ParallelDiskCacheLoader.cs': (
        ('            _asyncTranslationQueue = new BlockingCollection<AsyncProgramTranslation>(ThreadCount);\n            _programList = new SortedList<int, (CachedShaderProgram, byte[])>();\n            _backendParallelCompileThreads = Math.Min(Environment.ProcessorCount, 8); // Must be kept in sync with the backend code.\n        }\n\n',
         '            _asyncTranslationQueue = new BlockingCollection<AsyncProgramTranslation>(ThreadCount);\n            _programList = new SortedList<int, (CachedShaderProgram, byte[])>();\n            // RewindBox (adapt_shader_load_fast_link): Vulkan SPIR-V module creation has no OpenGL NVIDIA cap;\n            // keep a bounded 16..32 window so parallel _shaderQueue workers stay fed and CheckProgramLink hits published status.\n            _backendParallelCompileThreads = context.Capabilities.Api == TargetApi.Vulkan\n                ? Math.Clamp(Environment.ProcessorCount * 4, 16, 32)\n                : Math.Min(Environment.ProcessorCount, 8);\n        }\n\n'),
        ('            while (_validationQueue.TryPeek(out ProgramEntry entry))\n            {\n                ProgramLinkStatus result = entry.CachedProgram.HostProgram.CheckProgramLink(false);\n\n                if (result != ProgramLinkStatus.Incomplete)\n',
         '            while (_validationQueue.TryPeek(out ProgramEntry entry))\n            {\n                ProgramLinkStatus result = entry.CachedProgram.HostProgram.PeekLinkStatus(); // RewindBox (adapt_shader_load_fast_link)\n\n                if (result != ProgramLinkStatus.Incomplete)\n'),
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
