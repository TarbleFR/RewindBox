// Host check of adapt_readback_fence_queue's Vulkan side on a real device (lavapipe): FenceHolder.IsSignaledNoWait,
// MultiFenceHolder.IsSignaledNoWait and SyncManager.IsSignaled of the prepared Ryujinx.Graphics.Vulkan assembly, reached
// by reflection (internal types). No renderer: SyncManager.IsSignaled reads its handles only.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Threading;
using Silk.NET.Vulkan;

static unsafe class Program
{
    const BindingFlags Any = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance;
    static int checks;
    static readonly List<string> Failed = new();

    static void Check(bool ok, string message)
    {
        checks++;
        if (!ok) Failed.Add(message);
    }

    static object Manager() => new { checks = ManagerProbe.Checks, failed = ManagerProbe.Failed };

    static void Skip(string reason)
    {
        Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(new { skipped = reason, failed = new string[0], manager = Manager() }));
        Environment.Exit(ManagerProbe.Failed.Count == 0 ? 0 : 1);
    }

    static void Main()
    {
        ManagerProbe.Run();
        Vk vk;
        try { vk = Vk.GetApi(); } catch (Exception error) { Skip("no Vulkan loader: " + error.GetType().Name); return; }
        ApplicationInfo application = new() { SType = StructureType.ApplicationInfo, ApiVersion = Vk.Version11 };
        InstanceCreateInfo instanceInfo = new() { SType = StructureType.InstanceCreateInfo, PApplicationInfo = &application };
        if (vk.CreateInstance(in instanceInfo, null, out Instance instance) != Result.Success) { Skip("no Vulkan instance"); return; }
        uint count = 0;
        vk.EnumeratePhysicalDevices(instance, ref count, null);
        if (count == 0) { Skip("no Vulkan device"); return; }
        PhysicalDevice* physicalDevices = stackalloc PhysicalDevice[(int)count];
        vk.EnumeratePhysicalDevices(instance, ref count, physicalDevices);
        vk.GetPhysicalDeviceProperties(physicalDevices[0], out PhysicalDeviceProperties properties);
        string deviceName = new string((sbyte*)properties.DeviceName);
        float priority = 1f;
        DeviceQueueCreateInfo queueInfo = new() { SType = StructureType.DeviceQueueCreateInfo, QueueFamilyIndex = 0, QueueCount = 1, PQueuePriorities = &priority };
        DeviceCreateInfo deviceInfo = new() { SType = StructureType.DeviceCreateInfo, QueueCreateInfoCount = 1, PQueueCreateInfos = &queueInfo };
        if (vk.CreateDevice(physicalDevices[0], in deviceInfo, null, out Device device) != Result.Success) { Skip("no Vulkan logical device"); return; }
        vk.GetDeviceQueue(device, 0, 0, out Queue queue);

        Assembly vulkan = typeof(Ryujinx.Graphics.Vulkan.VulkanRenderer).Assembly;
        Type fenceType = vulkan.GetType("Ryujinx.Graphics.Vulkan.FenceHolder", true);
        Type multiType = vulkan.GetType("Ryujinx.Graphics.Vulkan.MultiFenceHolder", true);
        Type syncType = vulkan.GetType("Ryujinx.Graphics.Vulkan.SyncManager", true);
        Type handleType = syncType.GetNestedType("SyncHandle", BindingFlags.NonPublic);
        MethodInfo noWait = fenceType.GetMethod("IsSignaledNoWait", Any);
        MethodInfo tryGet = fenceType.GetMethod("TryGet", Any);
        FieldInfo references = fenceType.GetField("_referenceCount", Any);

        object NewFence(bool oneWaitAtATime) => Activator.CreateInstance(fenceType, new object[] { vk, device, oneWaitAtATime });
        bool NoWait(object holder) => (bool)noWait.Invoke(holder, null);
        Fence Raw(object holder) => (Fence)fenceType.GetMethod("GetUnsafe", Any).Invoke(holder, null);
        void Signal(object holder)
        {
            Fence fence = Raw(holder);
            Check(vk.QueueSubmit(queue, 0, null, fence) == Result.Success, "fence-only submission");
            Check(vk.WaitForFences(device, 1, in fence, true, 5_000_000_000UL) == Result.Success, "the fence signals");
        }

        foreach (bool oneWaitAtATime in new[] { true, false })
        {
            string mode = oneWaitAtATime ? " (one wait at a time, as MoltenVK)" : " (concurrent waits)";
            object fence = NewFence(oneWaitAtATime);
            Check(!NoWait(fence), "a fence not submitted is not signaled" + mode);
            Check((int)references.GetValue(fence) == 1, "the reference taken for the question is returned" + mode);
            Signal(fence);
            // A waiter's hold: TryGet takes a reference and, with one wait at a time, the holder's lock.
            object[] taken = { default(Fence) };
            Check((bool)tryGet.Invoke(fence, taken), "a waiter takes the fence" + mode);
            var watch = Stopwatch.StartNew();
            bool answer = NoWait(fence);
            Check(watch.ElapsedMilliseconds < 100, "a held fence is answered at once" + mode);
            Check(answer == !oneWaitAtATime, "held: not known with one wait at a time, read otherwise" + mode);
            fenceType.GetMethod("PutLock", Any).Invoke(fence, null);
            Check(NoWait(fence) && NoWait(fence), "signaled once released, and remembered" + mode);
            Check((int)references.GetValue(fence) == 1, "one reference left" + mode);
            ((IDisposable)fence).Dispose();
            Check((int)references.GetValue(fence) == 0 && NoWait(fence), "a consumed holder has signaled (no fence is read)" + mode);
            object consumed = NewFence(oneWaitAtATime);
            ((IDisposable)consumed).Dispose();
            Check(NoWait(consumed), "consumed before any signal: no reference, nothing read" + mode);
        }

        // MultiFenceHolder: every fence, none waited for.
        object multi = Activator.CreateInstance(multiType);
        MethodInfo addFence = multiType.GetMethod("AddFence", Any), removeFence = multiType.GetMethod("RemoveFence", Any);
        MethodInfo multiNoWait = multiType.GetMethod("IsSignaledNoWait", Any);
        bool Multi() => (bool)multiNoWait.Invoke(multi, null);
        Check(Multi(), "no fence: signaled");
        object first = NewFence(true), second = NewFence(true);
        addFence.Invoke(multi, new object[] { 0, first });
        addFence.Invoke(multi, new object[] { 3, second });
        Check(!Multi(), "two fences pending: not signaled");
        Signal(first);
        Check(!Multi(), "one of two signaled: not signaled");
        Signal(second);
        Check(Multi(), "both signaled");
        object third = NewFence(true);
        addFence.Invoke(multi, new object[] { 5, third });
        Check(!Multi(), "a later command buffer's fence pending: not signaled");
        removeFence.Invoke(multi, new object[] { 5 });
        Check(Multi(), "its command buffer consumed (fence removed): signaled");

        // SyncManager.IsSignaled over hand-made handles (no renderer is read on this path).
        object manager = RuntimeHelpers.GetUninitializedObject(syncType);
        object queueOfHandles = Activator.CreateInstance(typeof(Queue<>).MakeGenericType(handleType));
        object byId = Activator.CreateInstance(typeof(Dictionary<,>).MakeGenericType(typeof(ulong), handleType));
        syncType.GetField("_handles", Any).SetValue(manager, queueOfHandles);
        syncType.GetField("_handlesById", Any).SetValue(manager, byId);
        syncType.GetField("_firstHandle", Any).SetValue(manager, 10UL);
        MethodInfo isSignaled = syncType.GetMethod("IsSignaled", Any);
        bool Sync(ulong id) => (bool)isSignaled.Invoke(manager, new object[] { id });
        object NewHandle(ulong id, object waitable)
        {
            object handle = Activator.CreateInstance(handleType, true);
            handleType.GetField("ID").SetValue(handle, id);
            handleType.GetField("Waitable").SetValue(handle, waitable);
            handleType.GetField("FlushId").SetValue(handle, (ulong)syncType.GetField("_flushId", Any).GetValue(manager));
            byId.GetType().GetMethod("Add").Invoke(byId, new object[] { id, handle });
            queueOfHandles.GetType().GetMethod("Enqueue").Invoke(queueOfHandles, new object[] { handle });
            return handle;
        }

        Check(Sync(9) && Sync(0), "below the first handle: signalled and deleted");
        Check(!Sync(10), "not created yet (its command still queued to the backend): not signaled");
        object pendingFence = NewFence(true);
        object pendingWaitable = Activator.CreateInstance(multiType);
        addFence.Invoke(pendingWaitable, new object[] { 1, pendingFence });
        object handle10 = NewHandle(10, pendingWaitable);
        Signal(pendingFence);
        Check(!Sync(10), "its command buffer not submitted (no flush since its creation): not signaled, whatever the fence says");
        syncType.GetMethod("RegisterFlush", Any).Invoke(manager, null);
        object openFence = NewFence(true);
        object openWaitable = Activator.CreateInstance(multiType);
        addFence.Invoke(openWaitable, new object[] { 2, openFence });
        object handle11 = NewHandle(11, openWaitable);
        syncType.GetMethod("RegisterFlush", Any).Invoke(manager, null);
        Check(!Sync(11), "submitted, fence pending: not signaled");
        using (var held = new ManualResetEventSlim())
        using (var release = new ManualResetEventSlim())
        {
            var reader = new Thread(() => { lock (handle10) { held.Set(); release.Wait(10000); } });
            reader.Start();
            held.Wait(10000);
            var watch = Stopwatch.StartNew();
            bool answer = Sync(10);
            Check(!answer && watch.ElapsedMilliseconds < 100, "a reader waiting for the sync holds it: not known, answered at once");
            release.Set();
            reader.Join();
        }
        Check(Sync(10) && (bool)handleType.GetField("Signalled").GetValue(handle10), "submitted and signaled: true, and remembered on the handle");
        Signal(openFence);
        Check(Sync(11), "the later sync once its fence signals");
        handleType.GetField("Waitable").SetValue(handle11, null);
        handleType.GetField("Signalled").SetValue(handle11, false);
        Check(Sync(11), "a handle already cleaned up: signaled");

        // Cost of one question on a pending fence (host figure, lavapipe: vkGetFenceStatus plus the reference).
        object costFence = NewFence(true);
        const int Calls = 200_000;
        for (int i = 0; i < 2000; i++) NoWait(costFence);
        Func<bool> direct = (Func<bool>)Delegate.CreateDelegate(typeof(Func<bool>), costFence, noWait);
        var timer = Stopwatch.StartNew();
        bool any = false;
        for (int i = 0; i < Calls; i++) any |= direct();
        double nanoseconds = timer.Elapsed.TotalMilliseconds * 1e6 / Calls;
        Check(!any, "a pending fence stays pending");

        Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(new { device = deviceName, checks, failed = Failed, pendingQuestionNs = Math.Round(nanoseconds, 1), manager = Manager() }));
        Environment.Exit(Failed.Count == 0 && ManagerProbe.Failed.Count == 0 ? 0 : 1);
    }
}
