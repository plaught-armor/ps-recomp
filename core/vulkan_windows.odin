// Vulkan loader library on Windows.
package core

VK_LOADER :: "vulkan-1.dll"

// The loader name is the one the system resolves (VK_LOADER above); nothing
// to choose. Present so vk_instance can call it on every OS.
vk_loader_pick :: proc() {}
