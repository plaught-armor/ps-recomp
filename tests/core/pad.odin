package main

import "core:fmt"
import "core:os"
import "ps:core"
import sdl "vendor:sdl2"

// Hand every pending SDL event to core, as a window loop does.
@(private = "file")
pump :: proc() {
	e: sdl.Event
	for sdl.PollEvent(&e) {
		core.input_event(e)
	}
}

@(private = "file")
pad_detach :: proc(id: sdl.JoystickID) {
	for i in 0 ..< sdl.NumJoysticks() {
		if sdl.JoystickGetDeviceInstanceID(i) == id {
			sdl.JoystickDetachVirtual(i)
			return
		}
	}
}

// The prompt family after hotplug, through SDL's own events for virtual
// pads: a new pad takes the prompts; an unplug leaves a family still open,
// else goes to the lowest slot's pad, else the keyboard; a keyboard in use
// and DEVICE= stay; pad_device keeps the last pad's family. sdl2-compat
// types every virtual pad VIRTUAL (Xbox prompts) whatever its ids, so a
// press on another family is set by hand.
test_pad_device :: proc() {
	// Only the test's pads are game controllers, not ones plugged in here.
	sdl.SetHint("SDL_GAMECONTROLLER_IGNORE_DEVICES_EXCEPT", "0x0000/0x0000")
	if sdl.Init({.GAMECONTROLLER}) != 0 {
		fmt.eprintln("FAIL pad device: SDL init", sdl.GetError())
		os.exit(1)
	}
	defer sdl.Quit()
	attach :: proc() -> sdl.JoystickID {
		i := sdl.JoystickAttachVirtual(.GAMECONTROLLER, 6, 15, 0)
		id := sdl.JoystickGetDeviceInstanceID(i)
		pump()
		return id
	}
	detach :: proc(id: sdl.JoystickID) {
		pad_detach(id)
		pump()
	}
	fails := 0
	want :: proc(fails: ^int, what: string, d, pd: core.Input_Device) {
		if core.input.device != d || core.input.pad_device != pd {
			fmt.eprintln("FAIL pad device:", what, "is", core.input.device, core.input.pad_device, "want", d, pd)
			fails^ += 1
		}
	}
	os.unset_env(core.env_name("DEVICE"))
	core.input_init(false)
	pump()
	want(&fails, "start", .Keyboard, .Keyboard)
	a := attach()
	want(&fails, "pad added", .Xbox, .Xbox)
	b := attach()
	open := 0
	for p in core.input.pads {
		open += 1 if p != nil else 0
	}
	if open != 2 {
		fmt.eprintln("FAIL pad device: open pads", open)
		fails += 1
	}
	// A press on a family not open (by hand): the unplug goes to the pad
	// in the lowest slot.
	core.input.device, core.input.pad_device = .PlayStation, .PlayStation
	detach(b)
	want(&fails, "removed, other pad left", .Xbox, .PlayStation)
	// The family in use still open: it stays.
	b = attach()
	detach(a)
	want(&fails, "removed, family still open", .Xbox, .Xbox)
	core.input.pad_device = .Nintendo
	detach(b)
	want(&fails, "last removed", .Keyboard, .Nintendo)
	// A key pressed after a pad: the keyboard stays through the unplug.
	a = attach()
	key: sdl.Event
	key.type = .KEYDOWN
	key.key.keysym.scancode = .A
	core.input_event(key)
	detach(a)
	want(&fails, "removed, keyboard in use", .Keyboard, .Xbox)
	// DEVICE= pins the prompts through both.
	os.set_env(core.env_name("DEVICE"), "switch")
	core.input_init(false)
	a = attach()
	want(&fails, "added, DEVICE=switch", .Nintendo, .Nintendo)
	detach(a)
	want(&fails, "removed, DEVICE=switch", .Nintendo, .Nintendo)
	os.unset_env(core.env_name("DEVICE"))
	core.input_init(false)
	if fails > 0 {
		os.exit(1)
	}
	fmt.println("ok pad device")
}
