using System;
using System.Runtime.InteropServices;
using System.Text.Json;
using Ryujinx.Common.Configuration;
using Ryujinx.Common;

namespace Ryujinx.Library;

internal sealed class EmbeddedGraphicsSettings
{
    internal AspectRatio? Aspect;
    internal bool? HostMemoryBudget;
    internal bool? TextureRecompression;
    internal float Resolution = 1;
    // iOS compatibility default: never skip a draw while compiling its pipeline.
    // Persist completed shaders where the engine cache budget allows it.
    // Explicit per-game values still override these conservative defaults.
    internal bool ShaderCache = true;
    internal bool AsyncShaders = false;
    internal VSyncMode Vsync = VSyncMode.Switch;
    // A game mode that renders above 60 frames per second (a cheat or exefs patch such as a "120 FPS" enhancement) needs the
    // emulated display's vblank at that rate: "vsyncFps" selects VSyncMode.Custom with that interval (Switch's
    // UpdateVSyncInterval makes it TargetVSyncInterval, which SurfaceFlinger paces frames with). It overrides "vsync".
    internal const int MinVsyncFps = 30, MaxVsyncFps = 240;
    internal const string VsyncFpsRange = "RewindBox graphics vsyncFps: 30 to 240 frames per second.";
    internal int? VsyncFps;
    internal ScalingFilter Filter = ScalingFilter.Bilinear;
    // Null leaves the base default (On, matching standalone). An explicit
    // per-game value is the escape hatch for a title that misbehaves threaded.
    internal BackendThreading? Threading;
    // Core-only experimental controls, off for every fresh configuration.
    internal bool OcclusionQuerySync;
    internal bool RelaxQueryFlushing;
    // A second background pipeline compile worker, admitted by thermal state, memory headroom and load (Hogwarts Legacy
    // only; adapt_adaptive_compile_worker). Off until a device session shows its thermal and frame-time effect.
    internal bool SecondCompileWorker;
    // The host render and GPU threads' Mach time constraint at Nominal or Fair (adapt_host_frame_constraint).
    // Off by default after Segment 67 (IPA 970, Hogwarts Legacy Viaduc): the 2 ms / 4 ms RT tuple triggers XNU RT
    // overrun demotion on saturated >25 ms/frame threads (P-core share dropped to 2-13%, DrawIndexed slowed 3.1x-6.1x).
    // Leaving it false keeps both threads at time-shared user-interactive priority 47; "hostFrameConstraint": true remains the override.
    internal bool HostFrameConstraint = false;
    // RewindBox (adapt_host_constraint_adaptive): the constraint follows the host threads' saturation, every title.
    internal bool HostFrameConstraintAdaptive = true;
    // One lease per texture array and command buffer instead of a reference to each distinct view (Hogwarts Legacy only;
    // adapt_array_reference_leases). On by default; false references every distinct view in every command buffer, as before.
    internal bool ArrayReferenceLeases = true;
    // Cull mode, front face, depth and stencil test as dynamic states instead of pipeline key fields (Hogwarts Legacy only;
    // adapt_extended_dynamic_state). On by default; false keeps them in the pipeline keys, as before.
    internal bool ExtendedDynamicState = true;
    // The compile a draw waits for runs next, alone and at user-interactive QoS (Hogwarts Legacy only;
    // adapt_draw_wait_priority). On by default; false keeps the delivered compile scheduling.
    internal bool DrawWaitPriority = true;
    // Cached descriptor sets a pipeline layout no longer needs are released, so their pools and MoltenVK argument buffers go
    // (every title; adapt_descriptor_set_trim). On by default; false keeps every cached set for the session, as before.
    internal bool DescriptorSetTrim = true;
    // MoltenVK's submission thread (encoding, commits, presents) at the user-interactive QoS of the engine and guest threads,
    // through the queue's global priority (every title; adapt_queue_global_priority). On by default; false keeps the default
    // (medium: user-initiated) priority, as before.
    internal bool QueueGlobalPriority = true;
    // The render and GPU threads that leave the time constraint are set back to priority 47 through their precedence, the QoS
    // call being refused to them (Hogwarts Legacy only; adapt_constraint_release_priority). On by default; false leaves them at
    // the task's base priority, as before.
    internal bool ConstraintReleasePriority = true;
    // A bindless array already bound to its separate descriptor set is not sent to the backend again at every draw (every
    // title; adapt_array_bind_dedup). On by default; false re-sends it at every draw, as before.
    internal bool ArrayBindDedup = true;
    // The GPU thread wakes the render thread once per batch of 32 queued commands instead of at every command that finds it
    // idle (every title; adapt_render_wake_batching). On by default; false wakes it at every 0 -> 1 transition, as before.
    internal bool RenderWakeBatching = true;
    // Engine graphics backend selector: MoltenVK ("vulkan") remains the default and guaranteed automatic fallback.
    // Selecting "metal" probes the native Metal RHI foundation (Phases 0-1) before Phases 2-3 draw readiness.
    internal string GraphicsBackend = "vulkan";
    internal bool PreferMetalBackend => string.Equals(GraphicsBackend, "metal", StringComparison.Ordinal);

    internal static EmbeddedGraphicsSettings Parse(string text)
    {
        if (text == null || text.Length > 8192) throw new ArgumentException("Invalid graphics configuration.");
        using var document = JsonDocument.Parse(text);
        var root = document.RootElement;
        var settings = new EmbeddedGraphicsSettings();
        foreach (var property in root.EnumerateObject())
        {
            switch (property.Name)
            {
                case "occlusionQuerySync": settings.OcclusionQuerySync = property.Value.GetBoolean(); break;
                case "relaxQueryFlushing": settings.RelaxQueryFlushing = property.Value.GetBoolean(); break;
                case "secondCompileWorker": settings.SecondCompileWorker = property.Value.GetBoolean(); break;
                case "hostFrameConstraint": settings.HostFrameConstraint = property.Value.GetBoolean(); break;
                case "hostFrameConstraintAdaptive": settings.HostFrameConstraintAdaptive = property.Value.GetBoolean(); break;
                case "arrayReferenceLeases": settings.ArrayReferenceLeases = property.Value.GetBoolean(); break;
                case "extendedDynamicState": settings.ExtendedDynamicState = property.Value.GetBoolean(); break;
                case "drawWaitPriority": settings.DrawWaitPriority = property.Value.GetBoolean(); break;
                case "descriptorSetTrim": settings.DescriptorSetTrim = property.Value.GetBoolean(); break;
                case "queueGlobalPriority": settings.QueueGlobalPriority = property.Value.GetBoolean(); break;
                case "constraintReleasePriority": settings.ConstraintReleasePriority = property.Value.GetBoolean(); break;
                case "arrayBindDedup": settings.ArrayBindDedup = property.Value.GetBoolean(); break;
                case "renderWakeBatching": settings.RenderWakeBatching = property.Value.GetBoolean(); break;
                case "graphicsBackend":
                    string backend = property.Value.GetString();
                    if (backend != "vulkan" && backend != "metal")
                        throw new ArgumentException("Unsupported graphics backend.");
                    settings.GraphicsBackend = backend;
                    break;
                // Retired with adapt_readback_fence_queue (refuted on IPA 856): still a boolean, so a configuration that names
                // it keeps loading; it changes nothing.
                case "readBackFences": _ = property.Value.GetBoolean(); break;
                case "aspectRatio":
                    settings.Aspect = (AspectRatio)property.Value.GetInt32();
                    if (!Enum.IsDefined(settings.Aspect.Value)) throw new ArgumentException("Unsupported aspect ratio.");
                    break;
                case "hostMemoryBudget": settings.HostMemoryBudget = property.Value.GetBoolean(); break;
                case "textureRecompression": settings.TextureRecompression = property.Value.GetBoolean(); break;
                case "resolution": settings.Resolution = property.Value.GetSingle(); break;
                case "shaderCache": settings.ShaderCache = property.Value.GetBoolean(); break;
                case "asyncShaders": settings.AsyncShaders = property.Value.GetBoolean(); break;
                case "vsync": settings.Vsync = property.Value.GetBoolean() ? VSyncMode.Switch : VSyncMode.Unbounded; break;
                case "vsyncFps":
                    int fps = property.Value.GetInt32();
                    if (fps < MinVsyncFps || fps > MaxVsyncFps) throw new ArgumentOutOfRangeException("vsyncFps", VsyncFpsRange);
                    settings.VsyncFps = fps;
                    break;
                case "backendThreading": settings.Threading = property.Value.GetBoolean() ? BackendThreading.On : BackendThreading.Off; break;
                case "filter":
                    settings.Filter = property.Value.GetString() switch
                    {
                        "bilinear" => ScalingFilter.Bilinear, "nearest" => ScalingFilter.Nearest,
                        "fsr" => ScalingFilter.Fsr, "area" => ScalingFilter.Area,
                        _ => throw new ArgumentException("Unsupported scaling filter. MetalFX requires its native callbacks.")
                    };
                    break;
                default: throw new ArgumentException("Unknown graphics option: " + property.Name);
            }
        }
        if (!float.IsFinite(settings.Resolution) || settings.Resolution < 0.5f || settings.Resolution > 2f)
            throw new ArgumentOutOfRangeException("resolution");
        if (settings.VsyncFps.HasValue) settings.Vsync = VSyncMode.Custom;
        return settings;
    }

    internal Options Apply(Options options)
    {
        if (Aspect.HasValue) options.AspectRatio = Aspect.Value;
        if (HostMemoryBudget.HasValue) options.EnableHostMemoryBudgetTracking = HostMemoryBudget.Value;
        if (TextureRecompression.HasValue) options.EnableTextureRecompression = TextureRecompression.Value;
        options.ResScale = Resolution;
        options.DisableShaderCache = !ShaderCache;
        options.EnableAsyncShaderCompilation = AsyncShaders;
        options.VSyncMode = Vsync;
        // The custom interval only with "vsyncFps"; otherwise the session's own value (unused unless Custom) stays.
        if (VsyncFps.HasValue) options.CustomVSyncInterval = VsyncFps.Value;
        options.ScalingFilter = Filter;
        // The standalone app forces BackendThreading.On before every launch and
        // never applies its saved value (default Off), so an imported personal
        // config must not turn it off here either: only this per-game switch can.
        options.BackendThreading = Threading ?? BackendThreading.On;
        return options;
    }
}

partial class Library
{
    private static EmbeddedGraphicsSettings EmbeddedGraphics = new();

    private static bool EmbeddedIsHogwarts(string path)
    {
        // Read the actual launched content, not a stale preflight or UI id.
        // A failed identity check disables both experiments for this session.
        try
        {
            using var stream = System.IO.File.OpenRead(path);
            string extension = System.IO.Path.GetExtension(path).TrimStart('.').ToLowerInvariant();
            string title = GameInfoLoader.GetGameInfo(_virtualFileSystem, stream, extension)?.TitleId?.TrimEnd('\0');
            return string.Equals(title, "0100F7E00C70E000", StringComparison.OrdinalIgnoreCase);
        }
        catch { return false; }
    }

    // Uses the engine's existing SurfaceFlinger crop/ratio path. The session
    // gate rejects delayed UI callbacks after stop or for a different game.
    [UnmanagedCallersOnly(EntryPoint = "neostation_melonx_set_aspect_ratio")]
    public static int EmbeddedSetAspectRatio(long generation, int value)
    {
        if (!Enum.IsDefined((AspectRatio)value)) return 1;
        try
        {
            bool applied = false;
            bool current = EmbeddedSessions.WithInputs(generation, () =>
            {
                var window = _window;
                if (window?.Device?.Configuration == null) return;
                window.Device.Configuration.AspectRatio = (AspectRatio)value;
                applied = true;
            });
            return current && applied ? 0 : 2;
        }
        catch (Exception error) { EmbeddedLaunchDiagnostics.Fail("display", "displayUnavailable", error); return 3; }
    }

    [UnmanagedCallersOnly(EntryPoint = "neostation_melonx_configure_graphics")]
    public static int EmbeddedConfigureGraphics(nint jsonUtf8)
    {
        try
        {
            var settings = EmbeddedGraphicsSettings.Parse(Marshal.PtrToStringUTF8(jsonUtf8));
            lock (EmbeddedHostGate)
            {
                if (EmbeddedSessions.State != 0) return 2;
                EmbeddedGraphics = settings;
                return 0;
            }
        }
        catch (Exception error) { EmbeddedLaunchDiagnostics.Fail("graphics", "invalidGraphics", error); return 1; }
    }
}
