#+build !wasi
// The GPU GS's part of a port's overlay (overlay.odin): the port's picture
// drawn over the game's.
package ps2_gs

import vk "vendor:vulkan"
import "ps:core"

@(private = "file")
Overlay_PC :: struct {
	px:              vk.DeviceAddress,
	size, at, shown: [2]i32,
	shade:           f32,
	_:               u32,
}
#assert(size_of(Overlay_PC) == 40)

@(private = "file")
over: struct {
	pipe:   vk.Pipeline, // made at the first overlay, for fmt
	fmt:    vk.Format,
	layout: vk.PipelineLayout,
	views:  [dynamic]vk.ImageView, // the swapchain images', made with the first overlay after swap_create
}

// Draw the overlay onto view, an image of w x h pixels in the
// COLOR_ATTACHMENT_OPTIMAL layout, from s's own copy of its pixels.
@(private)
hw_overlay_record :: proc(s: ^Slot, view: vk.ImageView, format: vk.Format, w, h: u32) {
	if over.layout == 0 {over.layout = core.vk_layout_create({.FRAGMENT}, size_of(Overlay_PC))}
	if over.pipe != 0 && over.fmt != format {
		vk.DeviceWaitIdle(core.vkc.device)
		vk.DestroyPipeline(core.vkc.device, over.pipe, nil)
		over.pipe = 0
	}
	if over.pipe == 0 {
		over.fmt = format
		over.pipe = core.vk_draw_pipeline(#load("shaders/overlay.vert.spv"), #load("shaders/overlay.frag.spv"), over.layout,
			{format}, {{.R, .G, .B, .A}}, over = true)
	}
	o := &overlay
	n := int(o.w) * int(o.h)
	if s.over.size < n * 4 {
		hw_buf_free(&s.over) // s's last submit is over (vk_begin)
		s.over = core.vk_buf_create(n * 4, {.STORAGE_BUFFER}, {.HOST_VISIBLE, .HOST_COHERENT})
	}
	copy(([^]u32)(s.over.ptr)[:n], o.px[:n])
	attach := vk.RenderingAttachmentInfo {
		sType       = .RENDERING_ATTACHMENT_INFO,
		imageView   = view,
		imageLayout = .COLOR_ATTACHMENT_OPTIMAL,
		loadOp      = .LOAD,
		storeOp     = .STORE,
	}
	info := vk.RenderingInfo {
		sType                = .RENDERING_INFO,
		renderArea           = {extent = {w, h}},
		layerCount           = 1,
		colorAttachmentCount = 1,
		pColorAttachments    = &attach,
	}
	vk.CmdBeginRendering(s.cmd, &info)
	vk.CmdBindPipeline(s.cmd, .GRAPHICS, over.pipe)
	vp := vk.Viewport{0, 0, f32(w), f32(h), 0, 1}
	vk.CmdSetViewport(s.cmd, 0, 1, &vp)
	vk.CmdSetScissor(s.cmd, 0, 1, &info.renderArea)
	pc := Overlay_PC{px = s.over.addr, size = {o.w, o.h}, at = {o.x, o.y}, shown = {o.dw, o.dh}, shade = o.shade}
	vk.CmdPushConstants(s.cmd, over.layout, {.FRAGMENT}, 0, size_of(pc), &pc)
	vk.CmdDraw(s.cmd, 3, 1, 0, 0)
	vk.CmdEndRendering(s.cmd)
}

// The overlay onto swapchain image img, which the picture has been copied to.
@(private)
hw_overlay_swap :: proc(s: ^Slot, img: u32) {
	if over.views == nil {over.views = make([dynamic]vk.ImageView, core.long_allocator())}
	for len(over.views) < len(core.vkc.swap_imgs) {append(&over.views, vk.ImageView(0))}
	if over.views[img] == 0 {
		info := vk.ImageViewCreateInfo {
			sType            = .IMAGE_VIEW_CREATE_INFO,
			image            = core.vkc.swap_imgs[img],
			viewType         = .D2,
			format           = core.vkc.swap_fmt,
			subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
		}
		core.vk_check(vk.CreateImageView(core.vkc.device, &info, nil, &over.views[img]), "vkCreateImageView")
	}
	image_barrier(s.cmd, core.vkc.swap_imgs[img], .TRANSFER_DST_OPTIMAL, .COLOR_ATTACHMENT_OPTIMAL)
	hw_overlay_record(s, over.views[img], core.vkc.swap_fmt, core.vkc.swap_ext.width, core.vkc.swap_ext.height)
}

// The swapchain's images are about to go (swap_create, the device idle).
@(private)
hw_overlay_views_free :: proc() {
	for &v in over.views {
		if v != 0 {vk.DestroyImageView(core.vkc.device, v, nil)}
		v = 0
	}
}

// The overlay over a w x h image of the colour under, 0xAARRGGBB as the
// pixels returned: what a window of that size would show of it, for a test.
// Each call makes the image and frees it.
probe_hw_overlay :: proc(w, h: u32, under: u32, allocator := context.allocator) -> []u32 {
	d := core.vkc.device
	img, mem := core.vk_image_create(w, h, .B8G8R8A8_UNORM, {.COLOR_ATTACHMENT, .TRANSFER_SRC, .TRANSFER_DST})
	defer {vk.DestroyImage(d, img, nil); vk.FreeMemory(d, mem, nil)}
	view: vk.ImageView
	info := vk.ImageViewCreateInfo {
		sType            = .IMAGE_VIEW_CREATE_INFO,
		image            = img,
		viewType         = .D2,
		format           = .B8G8R8A8_UNORM,
		subresourceRange = {aspectMask = {.COLOR}, levelCount = 1, layerCount = 1},
	}
	core.vk_check(vk.CreateImageView(d, &info, nil, &view), "vkCreateImageView")
	defer vk.DestroyImageView(d, view, nil)
	out := core.vk_buf_create(int(w * h) * 4, {.TRANSFER_DST}, {.HOST_VISIBLE, .HOST_COHERENT})
	defer hw_buf_free(&out)
	s: Slot
	s.cmd, s.fence = core.vk_cmd_create()
	defer {
		vk.FreeCommandBuffers(d, core.vkc.pool, 1, &s.cmd)
		vk.DestroyFence(d, s.fence, nil)
		hw_buf_free(&s.over)
	}

	core.vk_begin(s.cmd, s.fence)
	image_barrier(s.cmd, img, .UNDEFINED, .TRANSFER_DST_OPTIMAL)
	c := vk.ClearColorValue{}
	for shift, i in ([4]u32{16, 8, 0, 24}) {c.float32[i] = f32(under >> shift & 0xff) / 255}
	vk.CmdClearColorImage(s.cmd, img, .TRANSFER_DST_OPTIMAL, &c, 1, &info.subresourceRange)
	image_barrier(s.cmd, img, .TRANSFER_DST_OPTIMAL, .COLOR_ATTACHMENT_OPTIMAL)
	hw_overlay_record(&s, view, .B8G8R8A8_UNORM, w, h)
	image_barrier(s.cmd, img, .COLOR_ATTACHMENT_OPTIMAL, .TRANSFER_SRC_OPTIMAL)
	r := vk.BufferImageCopy{imageSubresource = {aspectMask = {.COLOR}, layerCount = 1}, imageExtent = {w, h, 1}}
	vk.CmdCopyImageToBuffer(s.cmd, img, .TRANSFER_SRC_OPTIMAL, out.buf, 1, &r)
	core.vk_barrier(s.cmd)
	core.vk_submit(s.cmd, s.fence, 0, 0)
	vk.WaitForFences(core.vkc.device, 1, &s.fence, true, max(u64))
	px := make([]u32, int(w * h), allocator)
	copy(px, ([^]u32)(out.ptr)[:len(px)])
	return px
}
