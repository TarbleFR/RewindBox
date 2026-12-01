"""MoltenVK's submission thread (Metal encoding, commits, presents) at the user-interactive QoS of the threads it serves.

IPA 861 (private journals, Hogwarts Legacy, pid 8383, Core 9540bdcf; counts only). In the heavy area the Metal GPU is busy
16.4-20.3 ms a frame (the "GPU busy" of the pass detail lines, 30-40 % of the time), yet the render thread waits for a free
command buffer of its 16 in CommandBufferPool.ReturnAndRent: the "queue" part of the render stage lines grows from 0.05-0.26
ms a frame in the light scene to 1.0-2.4 ms in the heavy area, then 6-16 ms a frame (0.5-1.0 s per 5 s window) once the
device is Serious. MoltenVK's own statistics give 1.6-1.8 ms of Metal encoding a frame in the light scene and 11.3-24.6 ms
in the heavy area for 2-4 times the draws: the encoding thread is mostly waiting for a core (hw= waiting 50-415 % of the CPU
time used, performance cores at 1.5-2.4 GHz).

Cause (MoltenVK v1.4.2 MVKQueue::initExecQueue, read in the pinned revision db660224): with asynchronous submissions
(MeloNX's configuration) every vkQueueSubmit and vkQueuePresentKHR is encoded and committed on a serial dispatch queue
whose QoS comes from the queue's global priority: LOW utility, HIGH user-interactive, MEDIUM (the default when no
VkDeviceQueueGlobalPriorityCreateInfo is chained, Ryujinx's case) user-initiated, base priority 37. adapt_host_thread_class
put every guest thread, HLE service, timer and audio worker in the user-interactive class (47), and the render and GPU
threads are user-interactive or hold a time constraint: the one thread between the render thread and the GPU runs below
all of them, so under load the GPU waits for work it already has, the 16 command buffers fill up and presents slip.

Change (VulkanInitialization.cs, Library.cs; EmbeddedGraphicsSettings.cs in native/melonx; every title, "queueGlobalPriority"
true by default, false keeps the default (medium) priority on the same binary): when the device advertises
VK_KHR_global_priority or VK_EXT_global_priority, CreateDevice enables it and chains VkDeviceQueueGlobalPriorityCreateInfo
(VK_QUEUE_GLOBAL_PRIORITY_HIGH) to the queue create info: MoltenVK then creates its submission queue user-interactive at
relative priority 0, the class of the threads around it (not above them). A device creation that fails with it is retried
once without it (previous behaviour). One Info line says which priority the device got.

Not measured on an iPhone: read the "queue" part of the render stage lines, MoltenVK's Metal encoding per frame and the
present gaps in the heavy area against IPA 861 (6-16 ms of queue a frame once Serious), with the GPU busy figure for
comparison. Not changed: the queue priorities (1.0), the queue count, submissions, presents, the guest and host threads.
Fail closed on drift.
"""
import hashlib

from adapt_session import once

INIT = 'src/Ryujinx.Graphics.Vulkan/VulkanInitialization.cs'
LIBRARY = 'src/Ryujinx.Library/Library.cs'
# The final preparation with adapt_descriptor_set_trim (Library.cs carries its policy line).
BASELINE = {
    INIT: 'b6415deca550374afda38e399f41643dd3f075df6ae7ac72ed845479f06a17fd',
    LIBRARY: '4d7ec5d832fa9ac95dd8041c0c699a2cf8ff38d74c5e20de09ca89da9280fe95',
}


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name

    init = source / INIT
    once(init, '''    public unsafe static class VulkanInitialization
    {''', '''    /// <summary>
    /// RewindBox (adapt_queue_global_priority): whether the device queue asks VK_QUEUE_GLOBAL_PRIORITY_HIGH ("queueGlobalPriority",
    /// every title, on by default): MoltenVK's submission thread is then user-interactive instead of user-initiated.
    /// </summary>
    public static class QueuePriorityPolicy
    {
        public static bool High { get; set; } = true;
    }

    public unsafe static class VulkanInitialization
    {
        // RewindBox (adapt_queue_global_priority): VkDeviceQueueGlobalPriorityCreateInfo (KHR/EXT, core in Vulkan 1.4), with
        // the specification's values so that it does not depend on the binding's names.
        [StructLayout(LayoutKind.Sequential)]
        private struct QueueGlobalPriorityCreateInfo
        {
            public StructureType SType;
            public void* PNext;
            public int GlobalPriority;
        }

        private const StructureType QueueGlobalPriorityCreateInfoType = (StructureType)1000174000;
        private const int QueueGlobalPriorityHigh = 512;''')

    once(init, '''                enabledExtensions = [.. enabledExtensions, PresentTimingExtension];
            }

            nint* ppEnabledExtensions = stackalloc nint[enabledExtensions.Length];''', '''                enabledExtensions = [.. enabledExtensions, PresentTimingExtension];
            }

            // RewindBox (adapt_queue_global_priority): MoltenVK derives its submission thread's QoS from the queue's global
            // priority (HIGH: user-interactive; the default MEDIUM: user-initiated, below every engine and guest thread).
            string priorityExtension = !QueuePriorityPolicy.High ? null :
                physicalDevice.IsDeviceExtensionPresent("VK_KHR_global_priority") ? "VK_KHR_global_priority" :
                physicalDevice.IsDeviceExtensionPresent("VK_EXT_global_priority") ? "VK_EXT_global_priority" : null;
            QueueGlobalPriorityCreateInfo queuePriority = new()
            {
                SType = QueueGlobalPriorityCreateInfoType,
                GlobalPriority = QueueGlobalPriorityHigh,
            };

            if (priorityExtension != null)
            {
                enabledExtensions = [.. enabledExtensions, priorityExtension];
                queueCreateInfo.PNext = &queuePriority;
            }

            nint* ppEnabledExtensions = stackalloc nint[enabledExtensions.Length];''')

    once(init, '''            api.CreateDevice(physicalDevice.PhysicalDevice, in deviceCreateInfo, null, out Device device).ThrowOnError();

            for (int i = 0; i < enabledExtensions.Length; i++)
            {
                Marshal.FreeHGlobal(ppEnabledExtensions[i]);
            }

            return device;''', '''            Result created = api.CreateDevice(physicalDevice.PhysicalDevice, in deviceCreateInfo, null, out Device device);

            if (created != Result.Success && priorityExtension != null)
            {
                // RewindBox (adapt_queue_global_priority): refused with the priority: the previous creation, without it.
                Logger.Warning?.Print(LogClass.Gpu, $"Vulkan device creation with queue global priority high failed ({created}); retrying without it (adapt_queue_global_priority)");
                queueCreateInfo.PNext = null;
                deviceCreateInfo.EnabledExtensionCount = (uint)(enabledExtensions.Length - 1);
                Marshal.FreeHGlobal(ppEnabledExtensions[enabledExtensions.Length - 1]);
                ppEnabledExtensions[enabledExtensions.Length - 1] = 0;
                priorityExtension = null;
                created = api.CreateDevice(physicalDevice.PhysicalDevice, in deviceCreateInfo, null, out device);
            }

            created.ThrowOnError();
            Logger.Info?.Print(LogClass.Gpu, priorityExtension != null
                ? $"Vulkan queue global priority high ({priorityExtension}): MoltenVK's submission thread at user-interactive QoS (adapt_queue_global_priority)"
                : $"Vulkan queue global priority default ({(QueuePriorityPolicy.High ? "no global priority extension" : "queueGlobalPriority off")}) (adapt_queue_global_priority)");

            for (int i = 0; i < enabledExtensions.Length; i++)
            {
                if (ppEnabledExtensions[i] != 0)
                {
                    Marshal.FreeHGlobal(ppEnabledExtensions[i]);
                }
            }

            return device;''')

    library = source / LIBRARY
    once(library, '''            Ryujinx.Graphics.Vulkan.DescriptorSetTrimPolicy.Enabled = EmbeddedGraphics.DescriptorSetTrim;''',
         '''            Ryujinx.Graphics.Vulkan.DescriptorSetTrimPolicy.Enabled = EmbeddedGraphics.DescriptorSetTrim;
            // RewindBox (adapt_queue_global_priority): MoltenVK's submission thread at the user-interactive QoS of the threads
            // around it ("queueGlobalPriority", every title, on by default; read when the device is created).
            Ryujinx.Graphics.Vulkan.QueuePriorityPolicy.High = EmbeddedGraphics.QueueGlobalPriority;''')

    return [init, library]
