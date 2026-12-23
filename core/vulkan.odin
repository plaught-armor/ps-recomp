#+build !wasi
// Vulkan device shared by the GPU renderers: instance, device and queue,
// buffers with device addresses, and pipelines. Headless runs have no
// surface and render the same way. VK_LOADER is per OS (vulkan_<os>.odin).
package core

import "core:dynlib"
import "core:fmt"
import "core:strings"
import vk "vendor:vulkan"

Vk_Buf :: struct {
	buf:  vk.Buffer,
	mem:  vk.DeviceMemory,
	addr: vk.DeviceAddress,
	ptr:  [^]u8, // mapped, for host-visible buffers
	size: int,
}

vkc: struct {
	lib:       dynlib.Library, // the loader (VK_LOADER)
	instance:  vk.Instance,
	phys:      vk.PhysicalDevice,
	device:    vk.Device,
	queue:     vk.Queue,
	family:    u32,
	mem_props: vk.PhysicalDeviceMemoryProperties,
	pool:      vk.CommandPool,
	surface:   vk.SurfaceKHR,
	swap:      vk.SwapchainKHR,
	swap_fmt:  vk.Format,
	swap_ext:  vk.Extent2D,
	swap_imgs: [dynamic]vk.Image,
	swap_done: [dynamic]vk.Semaphore, // per image: rendering finished, safe to present
	// VK_KHR_dynamic_rendering_local_read is on (the device has it).
	local_read: bool,
	// shaderInt64 and shaderFloat64 are on (the device has both).
	wide:       bool,
	// Fragment shader pixel interlock is on: needed, or wanted and the
	// device has it with storage images of extended formats (on then too).
	interlock:  bool,
}

// Report a failed call; false when it failed.
vk_ok :: proc(r: vk.Result, what: string, loc := #caller_location) -> bool {
	if r != .SUCCESS {
		fmt.eprintfln("vulkan: %s failed: %v (%v)", what, r, loc)
	}
	return r == .SUCCESS
}

// A failed call ends the game: for calls only a broken or exhausted device
// fails, once vk_device has found one.
vk_check :: proc(r: vk.Result, what: string, loc := #caller_location) {
	if !vk_ok(r, what, loc) {
		exit(1, fmt.tprintf("vulkan: %s failed: %v", what, r))
	}
}

// Load the loader and create the instance with the surface extensions the
// window system needs; false, reported, when there is no Vulkan, with
// nothing left made (vk_release).
vk_instance :: proc(extensions: []cstring) -> bool {
	ok: bool
	vk_loader_pick()
	vkc.lib, ok = dynlib.load_library(VK_LOADER)
	if !ok {
		fmt.eprintln("vulkan:", VK_LOADER, "not found")
		return false
	}
	gipa, found := dynlib.symbol_address(vkc.lib, "vkGetInstanceProcAddr")
	if !found {
		fmt.eprintln("vulkan:", VK_LOADER, "lacks vkGetInstanceProcAddr")
		vk_release()
		return false
	}
	vk.load_proc_addresses_global(gipa)
	app := vk.ApplicationInfo {
		sType            = .APPLICATION_INFO,
		pApplicationName = "ps-recomp",
		apiVersion       = vk.API_VERSION_1_3,
	}
	// A portability driver (MoltenVK on macOS) is not seen without this bit set
	// and the portability extension enabled. Headless callers pass no
	// extensions at all, so enable it here rather than keying off that list:
	// without it the loader reports ERROR_INCOMPATIBLE_DRIVER with no driver.
	exts := make([]cstring, len(extensions) + 1, context.temp_allocator)
	copy(exts, extensions)
	info := vk.InstanceCreateInfo {
		sType                   = .INSTANCE_CREATE_INFO,
		pApplicationInfo        = &app,
		enabledExtensionCount   = u32(len(extensions)),
		ppEnabledExtensionNames = raw_data(extensions),
	}
	when ODIN_OS == .Darwin {
		n_exts := len(extensions)
		exts[n_exts] = vk.KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME
		n_exts += 1
		info.flags += {.ENUMERATE_PORTABILITY_KHR}
		info.enabledExtensionCount = u32(n_exts)
		info.ppEnabledExtensionNames = raw_data(exts)
	}
	if !vk_ok(vk.CreateInstance(&info, nil, &vkc.instance), "vkCreateInstance") {
		vk_release()
		return false
	}
	vk.load_proc_addresses_instance(vkc.instance)
	return true
}

// Pick the first Vulkan 1.3 device with a graphics and compute queue and
// the features every renderer uses (synchronization2, demote to helper
// invocation, independent blend; pixel interlock too when the caller's
// shaders need it), and create it with them; dynamic rendering local read
// and 64-bit shader arithmetic too when the device has them
// (vkc.local_read, vkc.wide), and with want_interlock pixel interlock and
// extended storage image formats when it has both (vkc.interlock). False,
// reported, when no device will do, with the instance and surface gone too
// (vk_release).
vk_device :: proc(pixel_interlock: bool, want_interlock := false) -> bool {
	n: u32
	if !vk_ok(vk.EnumeratePhysicalDevices(vkc.instance, &n, nil), "vkEnumeratePhysicalDevices") {
		vk_release()
		return false
	}
	devs := make([]vk.PhysicalDevice, n, context.temp_allocator)
	vk.EnumeratePhysicalDevices(vkc.instance, &n, raw_data(devs))
	for d in devs[:n] {
		// Vulkan 1.3's feature struct is only valid to ask a 1.3 device.
		dp: vk.PhysicalDeviceProperties
		vk.GetPhysicalDeviceProperties(d, &dp)
		name := cstring(&dp.deviceName[0])
		if dp.apiVersion < vk.API_VERSION_1_3 {
			fmt.eprintfln("vulkan: %s has Vulkan %d.%d, not 1.3", name, dp.apiVersion >> 22, (dp.apiVersion >> 12) & 0x3ff)
			continue
		}
		lock := vk.PhysicalDeviceFragmentShaderInterlockFeaturesEXT {
			sType = .PHYSICAL_DEVICE_FRAGMENT_SHADER_INTERLOCK_FEATURES_EXT,
		}
		v13 := vk.PhysicalDeviceVulkan13Features {
			sType = .PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
			pNext = &lock,
		}
		f2 := vk.PhysicalDeviceFeatures2 {
			sType = .PHYSICAL_DEVICE_FEATURES_2,
			pNext = &v13,
		}
		vk.GetPhysicalDeviceFeatures2(d, &f2)
		if lacks := vk_lacks(f2.features, v13, lock, pixel_interlock); lacks != "" {
			fmt.eprintfln("vulkan: %s lacks %s", name, lacks)
			continue
		}
		qn: u32
		vk.GetPhysicalDeviceQueueFamilyProperties(d, &qn, nil)
		qs := make([]vk.QueueFamilyProperties, qn, context.temp_allocator)
		vk.GetPhysicalDeviceQueueFamilyProperties(d, &qn, raw_data(qs))
		for q, i in qs {
			if .GRAPHICS not_in q.queueFlags || .COMPUTE not_in q.queueFlags {continue}
			if vkc.surface != 0 {
				present: b32
				vk.GetPhysicalDeviceSurfaceSupportKHR(d, u32(i), vkc.surface, &present)
				if !present {continue}
			}
			vkc.phys, vkc.family = d, u32(i)
			break
		}
		if vkc.phys != nil {break}
	}
	if vkc.phys == nil {
		fmt.eprintfln(
			"vulkan: no Vulkan 1.3 device with a graphics and compute queue, synchronization2, demote to helper invocation%s",
			pixel_interlock ? ", independent blend and fragment shader pixel interlock" : " and independent blend",
		)
		vk_release()
		return false
	}
	props: vk.PhysicalDeviceProperties
	vk.GetPhysicalDeviceProperties(vkc.phys, &props)
	fmt.eprintfln("vulkan: %s", cstring(&props.deviceName[0]))
	vk.GetPhysicalDeviceMemoryProperties(vkc.phys, &vkc.mem_props)
	ne: u32
	vk.EnumerateDeviceExtensionProperties(vkc.phys, nil, &ne, nil)
	eps := make([]vk.ExtensionProperties, ne, context.temp_allocator)
	vk.EnumerateDeviceExtensionProperties(vkc.phys, nil, &ne, raw_data(eps))
	read := vk.PhysicalDeviceDynamicRenderingLocalReadFeatures {
		sType = .PHYSICAL_DEVICE_DYNAMIC_RENDERING_LOCAL_READ_FEATURES,
	}
	for &e in eps {
		if cstring(&e.extensionName[0]) != vk.KHR_DYNAMIC_RENDERING_LOCAL_READ_EXTENSION_NAME {continue}
		f2 := vk.PhysicalDeviceFeatures2 {
			sType = .PHYSICAL_DEVICE_FEATURES_2,
			pNext = &read,
		}
		vk.GetPhysicalDeviceFeatures2(vkc.phys, &f2)
		vkc.local_read = bool(read.dynamicRenderingLocalRead)
	}
	read.pNext = nil
	have: vk.PhysicalDeviceFeatures
	vk.GetPhysicalDeviceFeatures(vkc.phys, &have)
	// shaderInt64 alone: the shaders' only 64-bit floating point was the
	// floor division in hi_draw.glsl, now exact integer arithmetic (floordiv),
	// so a device with int64 but no float64 (Apple's MoltenVK) draws hi-res.
	vkc.wide = bool(have.shaderInt64)
	vkc.interlock = pixel_interlock
	if want_interlock && !pixel_interlock && have.shaderStorageImageExtendedFormats {
		lock := vk.PhysicalDeviceFragmentShaderInterlockFeaturesEXT {
			sType = .PHYSICAL_DEVICE_FRAGMENT_SHADER_INTERLOCK_FEATURES_EXT,
		}
		f2 := vk.PhysicalDeviceFeatures2 {
			sType = .PHYSICAL_DEVICE_FEATURES_2,
			pNext = &lock,
		}
		vk.GetPhysicalDeviceFeatures2(vkc.phys, &f2)
		vkc.interlock = bool(lock.fragmentShaderPixelInterlock)
	}

	lock := vk.PhysicalDeviceFragmentShaderInterlockFeaturesEXT {
		sType                        = .PHYSICAL_DEVICE_FRAGMENT_SHADER_INTERLOCK_FEATURES_EXT,
		fragmentShaderPixelInterlock = true,
	}
	v13 := vk.PhysicalDeviceVulkan13Features {
		sType                          = .PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
		pNext                          = vkc.interlock ? &lock : nil,
		synchronization2               = true,
		shaderDemoteToHelperInvocation = true,
		dynamicRendering               = true,
	}
	if vkc.local_read {
		read.pNext = v13.pNext
		v13.pNext = &read
	}
	v12 := vk.PhysicalDeviceVulkan12Features {
		sType               = .PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
		pNext               = &v13,
		bufferDeviceAddress = true,
	}
	f2 := vk.PhysicalDeviceFeatures2 {
		sType = .PHYSICAL_DEVICE_FEATURES_2,
		pNext = &v12,
		features = {
			independentBlend         = true,
			fragmentStoresAndAtomics = true,
			shaderInt64              = b32(vkc.wide),
			shaderStorageImageExtendedFormats = b32(vkc.interlock && want_interlock),
		},
	}
	prio: f32 = 1
	qinfo := vk.DeviceQueueCreateInfo {
		sType            = .DEVICE_QUEUE_CREATE_INFO,
		queueFamilyIndex = vkc.family,
		queueCount       = 1,
		pQueuePriorities = &prio,
	}
	exts: [3]cstring
	n_exts: u32
	if vkc.interlock {exts[n_exts] = "VK_EXT_fragment_shader_interlock"; n_exts += 1}
	if vkc.local_read {exts[n_exts] = vk.KHR_DYNAMIC_RENDERING_LOCAL_READ_EXTENSION_NAME; n_exts += 1}
	if vkc.surface != 0 {exts[n_exts] = "VK_KHR_swapchain"; n_exts += 1}
	info := vk.DeviceCreateInfo {
		sType                   = .DEVICE_CREATE_INFO,
		pNext                   = &f2,
		queueCreateInfoCount    = 1,
		pQueueCreateInfos       = &qinfo,
		enabledExtensionCount   = n_exts,
		ppEnabledExtensionNames = &exts[0],
	}
	if !vk_ok(vk.CreateDevice(vkc.phys, &info, nil, &vkc.device), "vkCreateDevice") {
		vkc.device = nil
		vk_release()
		return false
	}
	vk.load_proc_addresses_device(vkc.device)
	vk.GetDeviceQueue(vkc.device, vkc.family, 0, &vkc.queue)
	pool := vk.CommandPoolCreateInfo {
		sType            = .COMMAND_POOL_CREATE_INFO,
		flags            = {.RESET_COMMAND_BUFFER},
		queueFamilyIndex = vkc.family,
	}
	if !vk_ok(vk.CreateCommandPool(vkc.device, &pool, nil, &vkc.pool), "vkCreateCommandPool") {
		vkc.pool = 0
		vk_release()
		return false
	}
	return true
}

// Pick the first Vulkan 1.1 device with a compute queue and limits of at
// least `invocations` a workgroup and `shared` bytes of workgroup memory, and
// create it with no feature or extension on: for a renderer made of compute
// shaders alone, on phones whose drivers vk_device would refuse. Buffers
// have no device address there (vk_buf_create is not for it). False,
// reported, when no device will do, with nothing left made (vk_release).
vk_compute_device :: proc(invocations, shared: u32) -> bool {
	n: u32
	if !vk_ok(vk.EnumeratePhysicalDevices(vkc.instance, &n, nil), "vkEnumeratePhysicalDevices") {
		vk_release()
		return false
	}
	devs := make([]vk.PhysicalDevice, n, context.temp_allocator)
	vk.EnumeratePhysicalDevices(vkc.instance, &n, raw_data(devs))
	props: vk.PhysicalDeviceProperties
	for d in devs[:n] {
		vk.GetPhysicalDeviceProperties(d, &props)
		l := &props.limits
		if props.apiVersion < vk.API_VERSION_1_1 || l.maxComputeWorkGroupInvocations < invocations || l.maxComputeSharedMemorySize < shared {continue}
		qn: u32
		vk.GetPhysicalDeviceQueueFamilyProperties(d, &qn, nil)
		qs := make([]vk.QueueFamilyProperties, qn, context.temp_allocator)
		vk.GetPhysicalDeviceQueueFamilyProperties(d, &qn, raw_data(qs))
		for q, i in qs {
			if .COMPUTE not_in q.queueFlags {continue}
			vkc.phys, vkc.family = d, u32(i)
			break
		}
		if vkc.phys != nil {break}
	}
	if vkc.phys == nil {
		fmt.eprintfln("vulkan: no Vulkan 1.1 device that computes in workgroups of %d with %d KiB", invocations, shared >> 10)
		vk_release()
		return false
	}
	fmt.eprintfln("vulkan: %s, compute only", cstring(&props.deviceName[0]))
	vk.GetPhysicalDeviceMemoryProperties(vkc.phys, &vkc.mem_props)
	prio: f32 = 1
	qinfo := vk.DeviceQueueCreateInfo {
		sType            = .DEVICE_QUEUE_CREATE_INFO,
		queueFamilyIndex = vkc.family,
		queueCount       = 1,
		pQueuePriorities = &prio,
	}
	exts := [1]cstring{"VK_KHR_portability_subset"} // a device that has it must be asked for it
	info := vk.DeviceCreateInfo {
		sType                   = .DEVICE_CREATE_INFO,
		queueCreateInfoCount    = 1,
		pQueueCreateInfos       = &qinfo,
		enabledExtensionCount   = 1 when ODIN_OS == .Darwin else 0,
		ppEnabledExtensionNames = &exts[0],
	}
	if !vk_ok(vk.CreateDevice(vkc.phys, &info, nil, &vkc.device), "vkCreateDevice") {
		vkc.device = nil
		vk_release()
		return false
	}
	vk.load_proc_addresses_device(vkc.device)
	vk.GetDeviceQueue(vkc.device, vkc.family, 0, &vkc.queue)
	pool := vk.CommandPoolCreateInfo {
		sType            = .COMMAND_POOL_CREATE_INFO,
		flags            = {.RESET_COMMAND_BUFFER},
		queueFamilyIndex = vkc.family,
	}
	if !vk_ok(vk.CreateCommandPool(vkc.device, &pool, nil, &vkc.pool), "vkCreateCommandPool") {
		vkc.pool = 0
		vk_release()
		return false
	}
	return true
}

// The features of those vk_device needs that a Vulkan 1.3 device lacks,
// pixel interlock among them when asked for, comma-separated; "" when it
// has them all.
@(private)
vk_lacks :: proc(
	f: vk.PhysicalDeviceFeatures,
	v13: vk.PhysicalDeviceVulkan13Features,
	lock: vk.PhysicalDeviceFragmentShaderInterlockFeaturesEXT,
	pixel_interlock: bool,
) -> string {
	names: [4]string
	n := 0
	if !v13.synchronization2 {names[n] = "synchronization2"; n += 1}
	if !v13.shaderDemoteToHelperInvocation {names[n] = "demote to helper invocation"; n += 1}
	if !f.independentBlend {names[n] = "independent blend"; n += 1}
	if pixel_interlock && !lock.fragmentShaderPixelInterlock {names[n] = "fragment shader pixel interlock"; n += 1}
	return strings.join(names[:n], ", ", context.temp_allocator)
}

// Print, once per device, its name and Vulkan version and whether it has
// the features a GPU renderer could build on: fragment shader pixel
// interlock, rasterization order color attachment access (EXT or ARM),
// dynamic rendering local read, shaderInt64 and shaderFloat64. Android
// prints these at startup, so a phone's log says what its GPU offers.
// Leaves nothing made (vk_release).
vk_facts :: proc() {
	if !vk_instance({}) {return}
	defer vk_release()
	n: u32
	if !vk_ok(vk.EnumeratePhysicalDevices(vkc.instance, &n, nil), "vkEnumeratePhysicalDevices") {return}
	devs := make([]vk.PhysicalDevice, n, context.temp_allocator)
	vk.EnumeratePhysicalDevices(vkc.instance, &n, raw_data(devs))
	for d in devs[:n] {
		dp: vk.PhysicalDeviceProperties
		vk.GetPhysicalDeviceProperties(d, &dp)
		ne: u32
		vk.EnumerateDeviceExtensionProperties(d, nil, &ne, nil)
		eps := make([]vk.ExtensionProperties, ne, context.temp_allocator)
		vk.EnumerateDeviceExtensionProperties(d, nil, &ne, raw_data(eps))
		has_lock, has_order, has_read: bool
		for &e in eps {
			switch string(cstring(&e.extensionName[0])) {
			case "VK_EXT_fragment_shader_interlock":
				has_lock = true
			case "VK_EXT_rasterization_order_attachment_access", "VK_ARM_rasterization_order_attachment_access":
				has_order = true
			case vk.KHR_DYNAMIC_RENDERING_LOCAL_READ_EXTENSION_NAME:
				has_read = true
			}
		}
		// Only the features of extensions the device has are asked for.
		lock := vk.PhysicalDeviceFragmentShaderInterlockFeaturesEXT {
			sType = .PHYSICAL_DEVICE_FRAGMENT_SHADER_INTERLOCK_FEATURES_EXT,
		}
		order := vk.PhysicalDeviceRasterizationOrderAttachmentAccessFeaturesEXT {
			sType = .PHYSICAL_DEVICE_RASTERIZATION_ORDER_ATTACHMENT_ACCESS_FEATURES_EXT,
		}
		read := vk.PhysicalDeviceDynamicRenderingLocalReadFeatures {
			sType = .PHYSICAL_DEVICE_DYNAMIC_RENDERING_LOCAL_READ_FEATURES,
		}
		f2 := vk.PhysicalDeviceFeatures2 {
			sType = .PHYSICAL_DEVICE_FEATURES_2,
		}
		if has_lock {lock.pNext = f2.pNext; f2.pNext = &lock}
		if has_order {order.pNext = f2.pNext; f2.pNext = &order}
		if has_read {read.pNext = f2.pNext; f2.pNext = &read}
		vk.GetPhysicalDeviceFeatures2(d, &f2)
		v := dp.apiVersion
		fmt.eprintfln(
			"vulkan: %s, Vulkan %d.%d.%d: pixel interlock %v, rasterization order color access %v, dynamic rendering local read %v, shaderInt64 %v, shaderFloat64 %v",
			cstring(&dp.deviceName[0]), v >> 22, (v >> 12) & 0x3ff, v & 0xfff,
			bool(lock.fragmentShaderPixelInterlock), bool(order.rasterizationOrderColorAttachmentAccess),
			bool(read.dynamicRenderingLocalRead), bool(f2.features.shaderInt64), bool(f2.features.shaderFloat64),
		)
		// What a rasterizer in compute shaders would have (docs of the
		// WebGPU GS): the subgroup, a workgroup, a storage buffer, and a
		// queue that computes.
		sub := vk.PhysicalDeviceSubgroupProperties {
			sType = .PHYSICAL_DEVICE_SUBGROUP_PROPERTIES,
		}
		p2 := vk.PhysicalDeviceProperties2 {
			sType = .PHYSICAL_DEVICE_PROPERTIES_2,
			pNext = &sub,
		}
		vk.GetPhysicalDeviceProperties2(d, &p2)
		nq: u32
		vk.GetPhysicalDeviceQueueFamilyProperties(d, &nq, nil)
		qs := make([]vk.QueueFamilyProperties, nq, context.temp_allocator)
		vk.GetPhysicalDeviceQueueFamilyProperties(d, &nq, raw_data(qs))
		computes := 0
		for q in qs {
			if .COMPUTE in q.queueFlags {computes += int(q.queueCount)}
		}
		l := &p2.properties.limits
		fmt.eprintfln(
			"vulkan: compute: subgroup %d %v, workgroup %d invocations %d KiB shared, storage buffer %d MiB, %d a stage, %d compute queues, timestamps %.1f ns, driver %x",
			sub.subgroupSize, sub.supportedOperations, l.maxComputeWorkGroupInvocations, l.maxComputeSharedMemorySize >> 10,
			l.maxStorageBufferRange >> 20, l.maxPerStageDescriptorStorageBuffers, computes,
			l.timestampPeriod if bool(l.timestampComputeAndGraphics) else 0, dp.driverVersion,
		)
		if vk_facts_text == "" {
			vk_facts_text = fmt.aprintf(
				"%s, Vulkan %d.%d.%d, interlock %s, ordered color %s, local read %s, int64 %s, subgroup %d, workgroup %d/%dK",
				cstring(&dp.deviceName[0]), v >> 22, (v >> 12) & 0x3ff, v & 0xfff,
				yes_no(bool(lock.fragmentShaderPixelInterlock)), yes_no(bool(order.rasterizationOrderColorAttachmentAccess)),
				yes_no(bool(read.dynamicRenderingLocalRead)), yes_no(bool(f2.features.shaderInt64)), sub.subgroupSize,
				l.maxComputeWorkGroupInvocations, l.maxComputeSharedMemorySize >> 10,
			)
		}
	}
}

// The first device's facts in one line, for "Check this phone"; "" before
// vk_facts, or with no Vulkan.
vk_facts_text: string

@(private = "file")
yes_no :: proc(b: bool) -> string {return "yes" if b else "no"}

// Undo vk_instance and vk_device, or as much of them as was made: the
// command pool, device, surface and instance destroyed and the loader
// unloaded, so a caller whose device would not do starts again clean (or
// draws without Vulkan). Only before anything else is made on the device.
vk_release :: proc() {
	if vkc.device != nil {
		vk.DeviceWaitIdle(vkc.device)
		if vkc.pool != 0 {vk.DestroyCommandPool(vkc.device, vkc.pool, nil)}
		vk.DestroyDevice(vkc.device, nil)
	}
	if vkc.instance != nil {
		if vkc.surface != 0 {vk.DestroySurfaceKHR(vkc.instance, vkc.surface, nil)}
		vk.DestroyInstance(vkc.instance, nil)
	}
	if vkc.lib != nil {dynlib.unload_library(vkc.lib)}
	delete(vkc.swap_imgs)
	delete(vkc.swap_done)
	vkc = {}
}

// The first memory type of `bits` with `want`. HOST_CACHED, which no device
// need have, is only preferred: without it reads back are slower, no
// different. Every device has a device-local type, and a host-visible
// coherent one for every buffer, so the rest is never missing.
vk_mem_type :: proc(bits: u32, want: vk.MemoryPropertyFlags) -> u32 {
	for need in ([2]vk.MemoryPropertyFlags{want, want - {.HOST_CACHED}}) {
		for i in 0 ..< vkc.mem_props.memoryTypeCount {
			if bits & (1 << i) != 0 && need <= vkc.mem_props.memoryTypes[i].propertyFlags {return i}
		}
	}
	fmt.panicf("vulkan: no memory type with %v", want)
}

// A buffer with a device address; host-visible ones stay mapped.
vk_buf_create :: proc(size: int, usage: vk.BufferUsageFlags, want: vk.MemoryPropertyFlags) -> (b: Vk_Buf) {
	b.size = size
	info := vk.BufferCreateInfo {
		sType = .BUFFER_CREATE_INFO,
		size  = vk.DeviceSize(size),
		usage = usage + {.SHADER_DEVICE_ADDRESS},
	}
	vk_check(vk.CreateBuffer(vkc.device, &info, nil, &b.buf), "vkCreateBuffer")
	req: vk.MemoryRequirements
	vk.GetBufferMemoryRequirements(vkc.device, b.buf, &req)
	flags := vk.MemoryAllocateFlagsInfo {
		sType = .MEMORY_ALLOCATE_FLAGS_INFO,
		flags = {.DEVICE_ADDRESS},
	}
	alloc := vk.MemoryAllocateInfo {
		sType           = .MEMORY_ALLOCATE_INFO,
		pNext           = &flags,
		allocationSize  = req.size,
		memoryTypeIndex = vk_mem_type(req.memoryTypeBits, want),
	}
	vk_check(vk.AllocateMemory(vkc.device, &alloc, nil, &b.mem), "vkAllocateMemory")
	vk_check(vk.BindBufferMemory(vkc.device, b.buf, b.mem, 0), "vkBindBufferMemory")
	addr := vk.BufferDeviceAddressInfo {
		sType  = .BUFFER_DEVICE_ADDRESS_INFO,
		buffer = b.buf,
	}
	b.addr = vk.GetBufferDeviceAddress(vkc.device, &addr)
	if .HOST_VISIBLE in want {
		p: rawptr
		vk_check(vk.MapMemory(vkc.device, b.mem, 0, vk.DeviceSize(size), {}, &p), "vkMapMemory")
		b.ptr = ([^]u8)(p)
	}
	return
}

vk_image_create :: proc(w, h: u32, format: vk.Format, usage: vk.ImageUsageFlags) -> (img: vk.Image, mem: vk.DeviceMemory) {
	info := vk.ImageCreateInfo {
		sType         = .IMAGE_CREATE_INFO,
		imageType     = .D2,
		format        = format,
		extent        = {w, h, 1},
		mipLevels     = 1,
		arrayLayers   = 1,
		samples       = {._1},
		tiling        = .OPTIMAL,
		usage         = usage,
		initialLayout = .UNDEFINED,
	}
	vk_check(vk.CreateImage(vkc.device, &info, nil, &img), "vkCreateImage")
	req: vk.MemoryRequirements
	vk.GetImageMemoryRequirements(vkc.device, img, &req)
	alloc := vk.MemoryAllocateInfo {
		sType           = .MEMORY_ALLOCATE_INFO,
		allocationSize  = req.size,
		memoryTypeIndex = vk_mem_type(req.memoryTypeBits, {.DEVICE_LOCAL}),
	}
	vk_check(vk.AllocateMemory(vkc.device, &alloc, nil, &mem), "vkAllocateMemory")
	vk_check(vk.BindImageMemory(vkc.device, img, mem, 0), "vkBindImageMemory")
	return
}

vk_shader_module :: proc(code: []u8) -> (m: vk.ShaderModule) {
	info := vk.ShaderModuleCreateInfo {
		sType    = .SHADER_MODULE_CREATE_INFO,
		codeSize = len(code),
		pCode    = ([^]u32)(raw_data(code)),
	}
	vk_check(vk.CreateShaderModule(vkc.device, &info, nil, &m), "vkCreateShaderModule")
	return
}

vk_layout_create :: proc(stages: vk.ShaderStageFlags, push: u32, sets: []vk.DescriptorSetLayout = nil) -> (l: vk.PipelineLayout) {
	rng := vk.PushConstantRange {
		stageFlags = stages,
		size       = push,
	}
	info := vk.PipelineLayoutCreateInfo {
		sType                  = .PIPELINE_LAYOUT_CREATE_INFO,
		setLayoutCount         = u32(len(sets)),
		pSetLayouts            = raw_data(sets),
		pushConstantRangeCount = 1,
		pPushConstantRanges    = &rng,
	}
	vk_check(vk.CreatePipelineLayout(vkc.device, &info, nil, &l), "vkCreatePipelineLayout")
	return
}

vk_compute_pipeline :: proc(code: []u8, layout: vk.PipelineLayout) -> (p: vk.Pipeline) {
	m := vk_shader_module(code)
	defer vk.DestroyShaderModule(vkc.device, m, nil)
	info := vk.ComputePipelineCreateInfo {
		sType = .COMPUTE_PIPELINE_CREATE_INFO,
		stage = {sType = .PIPELINE_SHADER_STAGE_CREATE_INFO, stage = {.COMPUTE}, module = m, pName = "main"},
		layout = layout,
	}
	vk_check(vk.CreateComputePipelines(vkc.device, 0, 1, &info, nil, &p), "vkCreateComputePipelines")
	return
}

// Triangle lists, unblended, into colour attachments of `formats` written
// through `masks` (one each); with none, the fragment shader does all
// memory access itself. `spec` sets the fragment shader's specialization
// constants.
vk_draw_pipeline :: proc(vert, frag: []u8, layout: vk.PipelineLayout, formats: []vk.Format = nil, masks: []vk.ColorComponentFlags = nil, spec: ^vk.SpecializationInfo = nil) -> (p: vk.Pipeline) {
	assert(len(formats) == len(masks) && len(formats) <= 4)
	vm, fm := vk_shader_module(vert), vk_shader_module(frag)
	defer {
		vk.DestroyShaderModule(vkc.device, vm, nil)
		vk.DestroyShaderModule(vkc.device, fm, nil)
	}
	stages := [2]vk.PipelineShaderStageCreateInfo {
		{sType = .PIPELINE_SHADER_STAGE_CREATE_INFO, stage = {.VERTEX}, module = vm, pName = "main"},
		{sType = .PIPELINE_SHADER_STAGE_CREATE_INFO, stage = {.FRAGMENT}, module = fm, pName = "main", pSpecializationInfo = spec},
	}
	vin := vk.PipelineVertexInputStateCreateInfo {
		sType = .PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
	}
	ia := vk.PipelineInputAssemblyStateCreateInfo {
		sType    = .PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
		topology = .TRIANGLE_LIST,
	}
	vp := vk.PipelineViewportStateCreateInfo {
		sType         = .PIPELINE_VIEWPORT_STATE_CREATE_INFO,
		viewportCount = 1,
		scissorCount  = 1,
	}
	rs := vk.PipelineRasterizationStateCreateInfo {
		sType       = .PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
		polygonMode = .FILL,
		cullMode    = {},
		frontFace   = .COUNTER_CLOCKWISE,
		lineWidth   = 1,
	}
	ms := vk.PipelineMultisampleStateCreateInfo {
		sType                = .PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
		rasterizationSamples = {._1},
	}
	blend: [4]vk.PipelineColorBlendAttachmentState
	for m, i in masks {
		blend[i].colorWriteMask = m
	}
	cb := vk.PipelineColorBlendStateCreateInfo {
		sType           = .PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
		attachmentCount = u32(len(masks)),
		pAttachments    = &blend[0],
	}
	dyn_states := [2]vk.DynamicState{.VIEWPORT, .SCISSOR}
	dyn := vk.PipelineDynamicStateCreateInfo {
		sType             = .PIPELINE_DYNAMIC_STATE_CREATE_INFO,
		dynamicStateCount = 2,
		pDynamicStates    = &dyn_states[0],
	}
	rend := vk.PipelineRenderingCreateInfo {
		sType                   = .PIPELINE_RENDERING_CREATE_INFO,
		colorAttachmentCount    = u32(len(formats)),
		pColorAttachmentFormats = raw_data(formats),
	}
	info := vk.GraphicsPipelineCreateInfo {
		sType               = .GRAPHICS_PIPELINE_CREATE_INFO,
		pNext               = &rend,
		stageCount          = 2,
		pStages             = &stages[0],
		pVertexInputState   = &vin,
		pInputAssemblyState = &ia,
		pViewportState      = &vp,
		pRasterizationState = &rs,
		pMultisampleState   = &ms,
		pColorBlendState    = &cb,
		pDynamicState       = &dyn,
		layout              = layout,
	}
	vk_check(vk.CreateGraphicsPipelines(vkc.device, 0, 1, &info, nil, &p), "vkCreateGraphicsPipelines")
	return
}

// Make every command before visible to every command after.
vk_barrier :: proc(cmd: vk.CommandBuffer) {
	mb := vk.MemoryBarrier {
		sType         = .MEMORY_BARRIER,
		srcAccessMask = {.MEMORY_READ, .MEMORY_WRITE},
		dstAccessMask = {.MEMORY_READ, .MEMORY_WRITE},
	}
	vk.CmdPipelineBarrier(cmd, {.ALL_COMMANDS}, {.ALL_COMMANDS}, {}, 1, &mb, 0, nil, 0, nil)
}

// A primary command buffer and its fence, made signalled (vk_begin waits
// for it first).
vk_cmd_create :: proc() -> (cmd: vk.CommandBuffer, fence: vk.Fence) {
	alloc := vk.CommandBufferAllocateInfo {
		sType              = .COMMAND_BUFFER_ALLOCATE_INFO,
		commandPool        = vkc.pool,
		level              = .PRIMARY,
		commandBufferCount = 1,
	}
	vk_check(vk.AllocateCommandBuffers(vkc.device, &alloc, &cmd), "vkAllocateCommandBuffers")
	finfo := vk.FenceCreateInfo {
		sType = .FENCE_CREATE_INFO,
		flags = {.SIGNALED},
	}
	vk_check(vk.CreateFence(vkc.device, &finfo, nil, &fence), "vkCreateFence")
	return
}

// Wait for cmd's last submit, then begin recording it again.
vk_begin :: proc(cmd: vk.CommandBuffer, fence: vk.Fence) {
	fence := fence
	vk.WaitForFences(vkc.device, 1, &fence, true, max(u64))
	vk.ResetFences(vkc.device, 1, &fence)
	vk.ResetCommandBuffer(cmd, {})
	info := vk.CommandBufferBeginInfo {
		sType = .COMMAND_BUFFER_BEGIN_INFO,
		flags = {.ONE_TIME_SUBMIT},
	}
	vk_check(vk.BeginCommandBuffer(cmd, &info), "vkBeginCommandBuffer")
}

// End cmd and submit it, signalling fence; waiting for semaphore `wait`
// before transfers and signalling `signal`, each when not 0.
vk_submit :: proc(cmd: vk.CommandBuffer, fence: vk.Fence, wait, signal: vk.Semaphore) {
	cmd, wait, signal := cmd, wait, signal
	vk_check(vk.EndCommandBuffer(cmd), "vkEndCommandBuffer")
	stage := vk.PipelineStageFlags{.TRANSFER}
	info := vk.SubmitInfo {
		sType                = .SUBMIT_INFO,
		waitSemaphoreCount   = wait != 0 ? 1 : 0,
		pWaitSemaphores      = &wait,
		pWaitDstStageMask    = &stage,
		commandBufferCount   = 1,
		pCommandBuffers      = &cmd,
		signalSemaphoreCount = signal != 0 ? 1 : 0,
		pSignalSemaphores    = &signal,
	}
	vk_check(vk.QueueSubmit(vkc.queue, 1, &info, fence), "vkQueueSubmit")
}
