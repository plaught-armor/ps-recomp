// The part of the NDK's native window API that SDL names, for toolchain.sh's
// build: Ubuntu's headers lack this file. The functions are libandroid's,
// the formats the API's, fixed since Android 2.3.
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ANativeWindow ANativeWindow;

enum {
	AHARDWAREBUFFER_FORMAT_R8G8B8A8_UNORM = 1,
	AHARDWAREBUFFER_FORMAT_R8G8B8X8_UNORM = 2,
	AHARDWAREBUFFER_FORMAT_R8G8B8_UNORM = 3,
	AHARDWAREBUFFER_FORMAT_R5G6B5_UNORM = 4,
	WINDOW_FORMAT_RGBA_8888 = 1,
	WINDOW_FORMAT_RGBX_8888 = 2,
	WINDOW_FORMAT_RGB_565 = 4,
};

void ANativeWindow_acquire(ANativeWindow *window);
void ANativeWindow_release(ANativeWindow *window);
int32_t ANativeWindow_getWidth(ANativeWindow *window);
int32_t ANativeWindow_getHeight(ANativeWindow *window);
int32_t ANativeWindow_getFormat(ANativeWindow *window);
int32_t ANativeWindow_setBuffersGeometry(ANativeWindow *window, int32_t width, int32_t height, int32_t format);

#ifdef __cplusplus
}
#endif
