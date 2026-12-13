"""RewindBox native Apple Metal RHI (Phases 0-4, opt-in with MoltenVK default & automatic fallback).

Changes (Ryujinx.Library.csproj, Library.cs, and Window/WindowBase.cs, on top of Lot 49):
- Links libRewindBoxMetalRhi.a (7 ObjC++ .mm files from REWINDBOX_METAL_RHI_ROOT plus 6 C++ SPIRV-Cross
  files from REWINDBOX_SPIRV_CROSS_ROOT for ios-arm64 / iossimulator-arm64 with -fvisibility=hidden)
  directly into Ryujinx.Library via DirectPInvoke("RewindBoxMetalRhi") + Metal/QuartzCore/Foundation/libc++.
- When EmbeddedGraphics.PreferMetalBackend is true ("metal" selected per game), CreateRenderer sets
  MetalRenderer.PipelineCacheScope and tries MetalRendererFoundation.TryCreateRenderer(GetNativeMetalLayer(), ...),
  falling back seamlessly to MoltenVK (VulkanRenderer) on any initialization failure. When false ("vulkan"
  default), zero Metal RHI code executes.
- Mirrors RewindBox query, present pacing, warm-up, pause cache checkpoint, guest-stop compile cancel,
  and teardown lifecycle hooks onto MetalRenderer when active.
"""
import hashlib
from pathlib import Path

PROJECT = 'src/Ryujinx.Library/Ryujinx.Library.csproj'
LIBRARY = 'src/Ryujinx.Library/Library.cs'
WINDOW_BASE = 'src/Ryujinx.Library/Window/WindowBase.cs'

BASELINE = {
    PROJECT: '30dc8b94a5c5a8dddc55f188bf30b568aa71507a523946b5547229109a13b5fa',
    LIBRARY: 'a43b1221472dff7f67cdc12bb1e73052d3deceacc251625ed3c0ba67af3f8a21',
    WINDOW_BASE: '7b8dc04b33ab9772da66a57d97e4e996cd2546596f26cc36b23714da93643d4e',
}

MARKER = 'RewindBoxMetalRhi 1: native Metal RHI static library'

CSPROJ_TARGET = '''  </Target>

  <!-- RewindBox (adapt_metal_rhi_foundation): native Apple Metal RHI + SPIRV-Cross static library (Phases 0-4) bound via DirectPInvoke. -->
  <ItemGroup Condition=" '$(RuntimeIdentifier)' == 'ios-arm64' or '$(RuntimeIdentifier)' == 'iossimulator-arm64' ">
    <DirectPInvoke Include="RewindBoxMetalRhi" />
  </ItemGroup>
  <Target Name="RewindBoxMetalRhi" BeforeTargets="LinkNative" DependsOnTargets="SetupOSSpecificProps">
    <Error Condition=" '$(RuntimeIdentifier)' != 'ios-arm64' and '$(RuntimeIdentifier)' != 'iossimulator-arm64' " Text="RewindBox Metal RHI: no reviewed target for RuntimeIdentifier '$(RuntimeIdentifier)'." />
    <Error Condition=" '$(REWINDBOX_METAL_RHI_ROOT)' == '' or !Exists('$(REWINDBOX_METAL_RHI_ROOT)/include/melonx_metal_rhi.h') " Text="RewindBox Metal RHI: REWINDBOX_METAL_RHI_ROOT does not name the native Metal RHI sources ('$(REWINDBOX_METAL_RHI_ROOT)')." />
    <Error Condition=" '$(REWINDBOX_SPIRV_CROSS_ROOT)' == '' or !Exists('$(REWINDBOX_SPIRV_CROSS_ROOT)/spirv_msl.cpp') " Text="RewindBox Metal RHI: REWINDBOX_SPIRV_CROSS_ROOT does not name the pinned SPIRV-Cross sources ('$(REWINDBOX_SPIRV_CROSS_ROOT)')." />
    <Error Condition=" '$(TargetTriple)' == '' " Text="RewindBox Metal RHI: the link has no target triple." />
    <Error Condition=" '$(CppLinker)' == '' " Text="RewindBox Metal RHI: the link has no compiler driver." />
    <PropertyGroup>
      <_RewindBoxMetalRhiRoot>$([System.IO.Path]::GetFullPath('$(REWINDBOX_METAL_RHI_ROOT)').TrimEnd('/'))</_RewindBoxMetalRhiRoot>
      <_RewindBoxSpirvCrossRoot>$([System.IO.Path]::GetFullPath('$(REWINDBOX_SPIRV_CROSS_ROOT)').TrimEnd('/'))</_RewindBoxSpirvCrossRoot>
      <_RewindBoxMetalRhiObjects>$([MSBuild]::NormalizeDirectory('$(MSBuildProjectDirectory)', '$(IntermediateOutputPath)', 'RewindBoxMetalRhi'))</_RewindBoxMetalRhiObjects>
      <_RewindBoxMetalRhiLibrary>$([MSBuild]::NormalizePath('$(MSBuildProjectDirectory)', '$(IntermediateOutputPath)', 'libRewindBoxMetalRhi.a'))</_RewindBoxMetalRhiLibrary>
      <_RewindBoxMetalRhiSysRoot Condition=" '$(SysRoot)' != '' ">-isysroot &quot;$(SysRoot)&quot; </_RewindBoxMetalRhiSysRoot>
      <_RewindBoxMetalRhiTarget Condition=" '$(RuntimeIdentifier)' == 'ios-arm64' ">arm64-apple-ios18.0</_RewindBoxMetalRhiTarget>
      <_RewindBoxMetalRhiTarget Condition=" '$(RuntimeIdentifier)' == 'iossimulator-arm64' ">arm64-apple-ios18.0-simulator</_RewindBoxMetalRhiTarget>
      <_RewindBoxMetalRhiMmFlags>-x objective-c++ -O2 -std=c++20 -fobjc-arc -fvisibility=hidden -fexceptions -DSPIRV_CROSS_NAMESPACE_OVERRIDE=rbx_spirv_cross -Wall -Wextra -Wno-unused-parameter -I&quot;$(_RewindBoxMetalRhiRoot)/include&quot; -I&quot;$(_RewindBoxSpirvCrossRoot)&quot;</_RewindBoxMetalRhiMmFlags>
      <_RewindBoxMetalRhiCppFlags>-x c++ -O2 -std=c++17 -fvisibility=hidden -fexceptions -DSPIRV_CROSS_NAMESPACE_OVERRIDE=rbx_spirv_cross -w -I&quot;$(_RewindBoxSpirvCrossRoot)&quot;</_RewindBoxMetalRhiCppFlags>
    </PropertyGroup>
    <ItemGroup>
      <_RewindBoxMetalRhiMmSource Include="$(_RewindBoxMetalRhiRoot)/src/rbx_metal_device.mm" />
      <_RewindBoxMetalRhiMmSource Include="$(_RewindBoxMetalRhiRoot)/src/rbx_metal_memory.mm" />
      <_RewindBoxMetalRhiMmSource Include="$(_RewindBoxMetalRhiRoot)/src/rbx_metal_shader.mm" />
      <_RewindBoxMetalRhiMmSource Include="$(_RewindBoxMetalRhiRoot)/src/rbx_metal_bindless.mm" />
      <_RewindBoxMetalRhiMmSource Include="$(_RewindBoxMetalRhiRoot)/src/rbx_metal_command.mm" />
      <_RewindBoxMetalRhiMmSource Include="$(_RewindBoxMetalRhiRoot)/src/rbx_metal_present.mm" />
      <_RewindBoxMetalRhiMmSource Include="$(_RewindBoxMetalRhiRoot)/src/rbx_metal_telemetry.mm" />
      <_RewindBoxSpirvCrossSource Include="$(_RewindBoxSpirvCrossRoot)/spirv_cross.cpp" />
      <_RewindBoxSpirvCrossSource Include="$(_RewindBoxSpirvCrossRoot)/spirv_parser.cpp" />
      <_RewindBoxSpirvCrossSource Include="$(_RewindBoxSpirvCrossRoot)/spirv_cross_parsed_ir.cpp" />
      <_RewindBoxSpirvCrossSource Include="$(_RewindBoxSpirvCrossRoot)/spirv_cfg.cpp" />
      <_RewindBoxSpirvCrossSource Include="$(_RewindBoxSpirvCrossRoot)/spirv_glsl.cpp" />
      <_RewindBoxSpirvCrossSource Include="$(_RewindBoxSpirvCrossRoot)/spirv_msl.cpp" />
    </ItemGroup>
    <Error Condition=" !Exists('%(_RewindBoxMetalRhiMmSource.Identity)') " Text="RewindBox Metal RHI: missing source %(_RewindBoxMetalRhiMmSource.Identity)" />
    <Error Condition=" !Exists('%(_RewindBoxSpirvCrossSource.Identity)') " Text="RewindBox Metal RHI: missing SPIRV-Cross source %(_RewindBoxSpirvCrossSource.Identity)" />
    <RemoveDir Directories="$(_RewindBoxMetalRhiObjects)" />
    <MakeDir Directories="$(_RewindBoxMetalRhiObjects)" />
    <Delete Files="$(_RewindBoxMetalRhiLibrary)" />
    <Exec Command="&quot;$(CppLinker)&quot; --target=$(_RewindBoxMetalRhiTarget) $(_RewindBoxMetalRhiSysRoot)$(_RewindBoxMetalRhiMmFlags) -c &quot;%(_RewindBoxMetalRhiMmSource.Identity)&quot; -o &quot;$(_RewindBoxMetalRhiObjects)%(_RewindBoxMetalRhiMmSource.Filename).o&quot;" IgnoreStandardErrorWarningFormat="true" />
    <Exec Command="&quot;$(CppLinker)&quot; --target=$(_RewindBoxMetalRhiTarget) $(_RewindBoxMetalRhiSysRoot)$(_RewindBoxMetalRhiCppFlags) -c &quot;%(_RewindBoxSpirvCrossSource.Identity)&quot; -o &quot;$(_RewindBoxMetalRhiObjects)%(_RewindBoxSpirvCrossSource.Filename).o&quot;" IgnoreStandardErrorWarningFormat="true" />
    <ItemGroup>
      <_RewindBoxMetalRhiObject Include="$(_RewindBoxMetalRhiObjects)*.o" />
    </ItemGroup>
    <Error Condition=" '@(_RewindBoxMetalRhiObject->Count())' != '13' " Text="RewindBox Metal RHI: @(_RewindBoxMetalRhiObject->Count()) objects were produced instead of 13." />
    <Exec Command="xcrun libtool -static -no_warning_for_no_symbols -o &quot;$(_RewindBoxMetalRhiLibrary)&quot; @(_RewindBoxMetalRhiObject->'&quot;%(FullPath)&quot;', ' ')" />
    <Error Condition=" !Exists('$(_RewindBoxMetalRhiLibrary)') " Text="RewindBox Metal RHI: the library was not produced: $(_RewindBoxMetalRhiLibrary)" />
    <ItemGroup>
      <LinkerArg Include="&quot;$(_RewindBoxMetalRhiLibrary)&quot;" />
      <LinkerArg Include="-lc++" />
      <LinkerArg Include="-framework" />
      <LinkerArg Include="Metal" />
      <LinkerArg Include="-framework" />
      <LinkerArg Include="QuartzCore" />
      <LinkerArg Include="-framework" />
      <LinkerArg Include="Foundation" />
    </ItemGroup>
    <Message Importance="high" Text="RewindBox Metal RHI: linking $(_RewindBoxMetalRhiLibrary) (13 objects, $(TargetTriple)); RewindBoxMetalRhi is bound directly." />
  </Target>
</Project>'''

CSPROJ_OLD = '''  </Target>
</Project>'''

LIBRARY_OLD = '''        private static IRenderer CreateRenderer(Options options, WindowBase window)
        {
            if (options.GraphicsBackend == GraphicsBackend.Vulkan)'''

LIBRARY_NEW = '''        private static IRenderer CreateRenderer(Options options, WindowBase window)
        {
            if (EmbeddedGraphics.PreferMetalBackend)
            {
                Ryujinx.Library.Metal.MetalRenderer.PipelineCacheScope ??= () => GraphicsConfig.TitleId;
                if (Ryujinx.Library.Metal.MetalRendererFoundation.TryCreateRenderer(GetNativeMetalLayer(), out var metalRenderer, out _))
                {
                    return metalRenderer;
                }
            }
            if (options.GraphicsBackend == GraphicsBackend.Vulkan)'''

LIBRARY_POLICY_OLD = '''            if (renderer is VulkanRenderer vulkan) vulkan.RelaxQueryFlushing = querySync && EmbeddedGraphics.RelaxQueryFlushing;
            // RewindBox (adapt_present_pacing): frames paced on glass only at VSync Switch (not with VSync disabled or
            // Unbounded, where the present target, if any, is the user's).
            if (renderer is VulkanRenderer pacedVulkan) pacedVulkan.PresentPacingAllowed = !options.DisableVSync && options.VSyncMode == Ryujinx.Common.Configuration.VSyncMode.Switch;
            // RewindBox (adapt_setprogram_warmup): binding a program translated during play waits for its shader modules,
            // not for its warm-up pipeline. Every title (adapt_playtime_warmup_all_titles: Super Smash Bros. Ultimate on
            // IPA 727 waited up to 1.4 s per 5 s in SetProgram with it off; draws are never skipped either way).
            if (renderer is VulkanRenderer warmUpVulkan) warmUpVulkan.DetachPlayTimeWarmUps = true;'''

LIBRARY_POLICY_NEW = '''            if (renderer is VulkanRenderer vulkan) vulkan.RelaxQueryFlushing = querySync && EmbeddedGraphics.RelaxQueryFlushing;
            // RewindBox (adapt_present_pacing): frames paced on glass only at VSync Switch (not with VSync disabled or
            // Unbounded, where the present target, if any, is the user's).
            if (renderer is VulkanRenderer pacedVulkan) pacedVulkan.PresentPacingAllowed = !options.DisableVSync && options.VSyncMode == Ryujinx.Common.Configuration.VSyncMode.Switch;
            // RewindBox (adapt_setprogram_warmup): binding a program translated during play waits for its shader modules,
            // not for its warm-up pipeline. Every title (adapt_playtime_warmup_all_titles: Super Smash Bros. Ultimate on
            // IPA 727 waited up to 1.4 s per 5 s in SetProgram with it off; draws are never skipped either way).
            if (renderer is VulkanRenderer warmUpVulkan) warmUpVulkan.DetachPlayTimeWarmUps = true;
            if (renderer is Ryujinx.Library.Metal.MetalRenderer metal)
            {
                metal.RelaxQueryFlushing = querySync && EmbeddedGraphics.RelaxQueryFlushing;
                metal.PresentPacingAllowed = !options.DisableVSync && options.VSyncMode == Ryujinx.Common.Configuration.VSyncMode.Switch;
                metal.DetachPlayTimeWarmUps = true;
            }'''

LIBRARY_PAUSE_OLD = '''                    if (paused && _emulationContext?.Gpu?.Renderer is Ryujinx.Graphics.GAL.IRenderer pausedRenderer &&
                        ((pausedRenderer as Ryujinx.Graphics.GAL.Multithreading.ThreadedRenderer)?.BaseRenderer ?? pausedRenderer) is VulkanRenderer pausedVulkan)
                    {
                        System.Threading.ThreadPool.UnsafeQueueUserWorkItem(_ => pausedVulkan.CheckpointPipelineCacheOnPause(), null);
                    }'''

LIBRARY_PAUSE_NEW = '''                    if (paused && _emulationContext?.Gpu?.Renderer is Ryujinx.Graphics.GAL.IRenderer pausedRenderer)
                    {
                        var unwrappedPaused = (pausedRenderer as Ryujinx.Graphics.GAL.Multithreading.ThreadedRenderer)?.BaseRenderer ?? pausedRenderer;
                        if (unwrappedPaused is VulkanRenderer pausedVulkan)
                        {
                            System.Threading.ThreadPool.UnsafeQueueUserWorkItem(_ => pausedVulkan.CheckpointPipelineCacheOnPause(), null);
                        }
                        else if (unwrappedPaused is Ryujinx.Library.Metal.MetalRenderer pausedMetal)
                        {
                            System.Threading.ThreadPool.UnsafeQueueUserWorkItem(_ => pausedMetal.CheckpointPipelineCacheOnPause(), null);
                        }
                    }'''

WINDOW_CANCEL_OLD = '''        private void CancelRendererCompilesAtGuestStop()
        {
            if (Renderer is not Ryujinx.Graphics.Vulkan.VulkanRenderer vulkan)
            {
                return;
            }

            try
            {
                long start = Stopwatch.GetTimestamp();

                if (vulkan.CancelCompilesAtGuestStop(out int shaderModules, out int pipelines))'''

WINDOW_CANCEL_NEW = '''        private void CancelRendererCompilesAtGuestStop()
        {
            if (Renderer is Ryujinx.Library.Metal.MetalRenderer metal)
            {
                try
                {
                    long start = Stopwatch.GetTimestamp();
                    if (metal.CancelCompilesAtGuestStop(out int shaderModules, out int pipelines))
                    {
                        Ryujinx.Common.EmbeddedLaunchDiagnostics.Record("teardown", "guestCompilesCancelled", detail:
                            $"cancelled before a thread took them: shader modules {shaderModules}, pipelines {pipelines}; " +
                            $"{(Stopwatch.GetTimestamp() - start) * 1000 / Stopwatch.Frequency} ms; the drain's program disposals do not wait for them");
                    }
                }
                catch (Exception error)
                {
                    Ryujinx.Common.EmbeddedLaunchDiagnostics.Record("teardown", "guestCompileCancelFailed", detail: $"{error.GetType().Name}: {error.Message}");
                }
                return;
            }
            if (Renderer is not Ryujinx.Graphics.Vulkan.VulkanRenderer vulkan)
            {
                return;
            }

            try
            {
                long start = Stopwatch.GetTimestamp();

                if (vulkan.CancelCompilesAtGuestStop(out int shaderModules, out int pipelines))'''

WINDOW_TEARDOWN_OLD = '''        private void BeginRendererTeardown()
        {
            if (Renderer is not Ryujinx.Graphics.Vulkan.VulkanRenderer vulkan)
            {
                return;
            }

            try
            {
                vulkan.BeginTeardown();
            }'''

WINDOW_TEARDOWN_NEW = '''        private void BeginRendererTeardown()
        {
            if (Renderer is Ryujinx.Library.Metal.MetalRenderer metal)
            {
                try
                {
                    metal.BeginTeardown();
                }
                catch (Exception error)
                {
                    Ryujinx.Common.EmbeddedLaunchDiagnostics.Record("teardown", "compileCancelFailed", detail: $"{error.GetType().Name}: {error.Message}");
                }
                return;
            }
            if (Renderer is not Ryujinx.Graphics.Vulkan.VulkanRenderer vulkan)
            {
                return;
            }

            try
            {
                vulkan.BeginTeardown();
            }'''

FILE_PAIRS = {
    PROJECT: [(CSPROJ_OLD, CSPROJ_TARGET)],
    LIBRARY: [
        (LIBRARY_OLD, LIBRARY_NEW),
        (LIBRARY_POLICY_OLD, LIBRARY_POLICY_NEW),
        (LIBRARY_PAUSE_OLD, LIBRARY_PAUSE_NEW),
    ],
    WINDOW_BASE: [
        (WINDOW_CANCEL_OLD, WINDOW_CANCEL_NEW),
        (WINDOW_TEARDOWN_OLD, WINDOW_TEARDOWN_NEW),
    ],
}


def _once_lf(path, old: str, new: str):
    text = path.read_text(encoding='utf-8-sig').replace('\r\n', '\n')
    assert text.count(old) == 1, (str(path), old[:90], text.count(old))
    path.write_bytes(text.replace(old, new, 1).encode('utf-8'))


def apply(source):
    source = Path(source)
    for relative, expected in BASELINE.items():
        actual = hashlib.sha256((source / relative).read_bytes()).hexdigest()
        assert actual == expected, (relative, actual, expected)
    for relative in BASELINE:
        path = source / relative
        for old, new in FILE_PAIRS[relative]:
            _once_lf(path, old, new)
    return [source / relative for relative in BASELINE]
