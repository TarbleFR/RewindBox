"""RewindBox native Apple Metal RHI foundation (Phase 0-1, opt-in with MoltenVK default & automatic fallback).

Changes (Ryujinx.Library.csproj and Library.cs, on top of Lot 49):
- Links libRewindBoxMetalRhi.a (compiled from REWINDBOX_METAL_RHI_ROOT for ios-arm64 / iossimulator-arm64 with
  -fvisibility=hidden) directly into Ryujinx.Library via DirectPInvoke("RewindBoxMetalRhi") + Metal/QuartzCore/Foundation.
- When EmbeddedGraphics.PreferMetalBackend is true ("metal" selected per game), CreateRenderer probes Phase 0-1
  Metal RHI capabilities/allocator (MTLDevice, CAMetalLayer, unified 16 KiB no-copy, MTLHeap, Memoryless), logs
  [MeloNX:core] stage="metalRhi", disposes the probe (Phases 2-3 draw/shader path pending), and falls back seamlessly
  to MoltenVK (VulkanRenderer). When false ("vulkan" default), zero Metal RHI code executes.
"""
from __future__ import annotations

import hashlib


PROJECT = 'src/Ryujinx.Library/Ryujinx.Library.csproj'
LIBRARY = 'src/Ryujinx.Library/Library.cs'

BASELINE = {
    PROJECT: '30dc8b94a5c5a8dddc55f188bf30b568aa71507a523946b5547229109a13b5fa',
    LIBRARY: 'a43b1221472dff7f67cdc12bb1e73052d3deceacc251625ed3c0ba67af3f8a21',
}

MARKER = 'RewindBoxMetalRhi 1: native Metal RHI static library'

CSPROJ_TARGET = '''  </Target>

  <!-- RewindBox (adapt_metal_rhi_foundation): native Apple Metal RHI static library (Phase 0-1) bound via DirectPInvoke. -->
  <ItemGroup Condition=" '$(RuntimeIdentifier)' == 'ios-arm64' or '$(RuntimeIdentifier)' == 'iossimulator-arm64' ">
    <DirectPInvoke Include="RewindBoxMetalRhi" />
  </ItemGroup>
  <Target Name="RewindBoxMetalRhi" BeforeTargets="LinkNative" DependsOnTargets="SetupOSSpecificProps">
    <Error Condition=" '$(RuntimeIdentifier)' != 'ios-arm64' and '$(RuntimeIdentifier)' != 'iossimulator-arm64' " Text="RewindBox Metal RHI: no reviewed target for RuntimeIdentifier '$(RuntimeIdentifier)'." />
    <Error Condition=" '$(REWINDBOX_METAL_RHI_ROOT)' == '' or !Exists('$(REWINDBOX_METAL_RHI_ROOT)/include/melonx_metal_rhi.h') " Text="RewindBox Metal RHI: REWINDBOX_METAL_RHI_ROOT does not name the native Metal RHI sources ('$(REWINDBOX_METAL_RHI_ROOT)')." />
    <Error Condition=" '$(TargetTriple)' == '' " Text="RewindBox Metal RHI: the link has no target triple." />
    <Error Condition=" '$(CppLinker)' == '' " Text="RewindBox Metal RHI: the link has no compiler driver." />
    <PropertyGroup>
      <_RewindBoxMetalRhiRoot>$([System.IO.Path]::GetFullPath('$(REWINDBOX_METAL_RHI_ROOT)').TrimEnd('/'))</_RewindBoxMetalRhiRoot>
      <_RewindBoxMetalRhiObjects>$([MSBuild]::NormalizeDirectory('$(MSBuildProjectDirectory)', '$(IntermediateOutputPath)', 'RewindBoxMetalRhi'))</_RewindBoxMetalRhiObjects>
      <_RewindBoxMetalRhiLibrary>$([MSBuild]::NormalizePath('$(MSBuildProjectDirectory)', '$(IntermediateOutputPath)', 'libRewindBoxMetalRhi.a'))</_RewindBoxMetalRhiLibrary>
      <_RewindBoxMetalRhiSysRoot Condition=" '$(SysRoot)' != '' ">-isysroot &quot;$(SysRoot)&quot; </_RewindBoxMetalRhiSysRoot>
      <_RewindBoxMetalRhiMinOs Condition=" '$(RuntimeIdentifier)' == 'ios-arm64' ">-miphoneos-version-min=18.0</_RewindBoxMetalRhiMinOs>
      <_RewindBoxMetalRhiMinOs Condition=" '$(RuntimeIdentifier)' == 'iossimulator-arm64' ">-mios-simulator-version-min=18.0</_RewindBoxMetalRhiMinOs>
      <_RewindBoxMetalRhiFlags>-O2 -std=c++20 -fobjc-arc -fvisibility=hidden -Wall -Wextra -Werror $(_RewindBoxMetalRhiMinOs) -I&quot;$(_RewindBoxMetalRhiRoot)/include&quot;</_RewindBoxMetalRhiFlags>
    </PropertyGroup>
    <ItemGroup>
      <_RewindBoxMetalRhiSource Include="$(_RewindBoxMetalRhiRoot)/src/rbx_metal_device.mm" />
      <_RewindBoxMetalRhiSource Include="$(_RewindBoxMetalRhiRoot)/src/rbx_metal_memory.mm" />
      <_RewindBoxMetalRhiSource Include="$(_RewindBoxMetalRhiRoot)/src/rbx_metal_telemetry.mm" />
    </ItemGroup>
    <Error Condition=" !Exists('%(_RewindBoxMetalRhiSource.Identity)') " Text="RewindBox Metal RHI: missing source %(_RewindBoxMetalRhiSource.Identity)" />
    <RemoveDir Directories="$(_RewindBoxMetalRhiObjects)" />
    <MakeDir Directories="$(_RewindBoxMetalRhiObjects)" />
    <Delete Files="$(_RewindBoxMetalRhiLibrary)" />
    <Exec Command="&quot;$(CppLinker)&quot; --target=$(TargetTriple) $(_RewindBoxMetalRhiSysRoot)$(_RewindBoxMetalRhiFlags) -c &quot;%(_RewindBoxMetalRhiSource.Identity)&quot; -o &quot;$(_RewindBoxMetalRhiObjects)%(_RewindBoxMetalRhiSource.Filename).o&quot;" />
    <ItemGroup>
      <_RewindBoxMetalRhiObject Include="$(_RewindBoxMetalRhiObjects)*.o" />
    </ItemGroup>
    <Error Condition=" '@(_RewindBoxMetalRhiObject->Count())' != '3' " Text="RewindBox Metal RHI: @(_RewindBoxMetalRhiObject->Count()) objects were produced instead of 3." />
    <Exec Command="xcrun libtool -static -no_warning_for_no_symbols -o &quot;$(_RewindBoxMetalRhiLibrary)&quot; @(_RewindBoxMetalRhiObject->'&quot;%(FullPath)&quot;', ' ')" />
    <Error Condition=" !Exists('$(_RewindBoxMetalRhiLibrary)') " Text="RewindBox Metal RHI: the library was not produced: $(_RewindBoxMetalRhiLibrary)" />
    <ItemGroup>
      <LinkerArg Include="&quot;$(_RewindBoxMetalRhiLibrary)&quot;" />
      <LinkerArg Include="-framework" />
      <LinkerArg Include="Metal" />
      <LinkerArg Include="-framework" />
      <LinkerArg Include="QuartzCore" />
      <LinkerArg Include="-framework" />
      <LinkerArg Include="Foundation" />
    </ItemGroup>
    <Message Importance="high" Text="RewindBox Metal RHI: linking $(_RewindBoxMetalRhiLibrary) (3 objects, $(TargetTriple)); RewindBoxMetalRhi is bound directly." />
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
                if (Ryujinx.Library.Metal.MetalRendererFoundation.TryInitialize(GetNativeMetalLayer(), out var metalFoundation, out string metalDetail))
                {
                    if (metalFoundation.IsFullRenderReady)
                    {
                        // Reserved for Phase 2-3 once MetalRenderer implements full IRenderer draw/shader pipeline.
                    }
                    Ryujinx.Common.EmbeddedLaunchDiagnostics.Record("metalRhi", "fallbackToMoltenVk",
                        detail: "Phase 0-1 Metal RHI probe succeeded (draw pipeline pending Phase 2-3); falling back to MoltenVK. " + metalDetail);
                    metalFoundation.Dispose();
                }
                else
                {
                    Ryujinx.Common.EmbeddedLaunchDiagnostics.Record("metalRhi", "fallbackToMoltenVk",
                        detail: "Metal RHI unavailable; falling back to MoltenVK. " + metalDetail);
                }
            }

            if (options.GraphicsBackend == GraphicsBackend.Vulkan)'''

FILE_PAIRS = {
    PROJECT: [(CSPROJ_OLD, CSPROJ_TARGET)],
    LIBRARY: [(LIBRARY_OLD, LIBRARY_NEW)],
}


def _once_lf(path, old: str, new: str):
    text = path.read_text(encoding='utf-8-sig').replace('\r\n', '\n')
    assert text.count(old) == 1, (str(path), old[:90], text.count(old))
    path.write_bytes(text.replace(old, new, 1).encode('utf-8'))


def apply(source):
    for relative, expected in BASELINE.items():
        path = source / relative
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        assert actual == expected, f'{relative}: {actual} != {expected}'
        for old, new in FILE_PAIRS[relative]:
            _once_lf(path, old, new)
    return [source / relative for relative in BASELINE]
