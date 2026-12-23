// The cape in the frame formats games use: FIELD, PAL or CT16 set by the build.
#include "tour.h"

int main(void) {
#if defined(FIELD) // half the lines each vblank, shown as one field
	static const Video v = {.width = 512, .height = 224, .psm = PSMCT32, .zpsm = PSMZ24, .field = 1};
	const char *label = "FIELD 512 BY 224 AT 60";
#elif defined(PAL)
	static const Video v = {.width = 512, .height = 512, .psm = PSMCT32, .zpsm = PSMZ24, .pal = 1};
	const char *label = "PAL 512 BY 512 AT 50";
#else
	static const Video v = {.width = 640, .height = 448, .psm = PSMCT16S, .zpsm = PSMZ16S, .dither = 1};
	const char *label = "16 BIT 640 BY 448, DITHERED";
#endif
	tour_start(&v);
	for (;;) {
		tour_camera(0.8f);
		tour_world();
		tour_end(label);
	}
}
