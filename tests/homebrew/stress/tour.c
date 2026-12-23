#include "tour.h"

float now;

void tour_start(const Video *v) {
	boot();
	video_init(v);
	pak_load("CAPE.PAK");
	font = texture("font.tex", 0);
	world_load();
	world_lights();
}

void tour_camera(float speed) {
	float i = now * speed;
	int n = place.trail - 6, k = (int)i % (2 * n);
	float f = i - (int)i;
	if (k >= n) k = 2 * n - 1 - k, f = 1 - f;
	const float *a = place.path[k], *b = place.path[k + 1], *c = place.path[k + 5];
	float side = 4 * fsin(now * 0.23f);
	float eye[3] = {flerp(a[0], b[0], f) + side - 3, 0, flerp(a[2], b[2], f)};
	static float h, at[3];
	float want = land_height(eye[0], eye[2]) + 4 + 1.5f * fsin(now * 0.31f);
	h += (want - h) * (h ? 0.04f : 1);
	eye[1] = h;
	float to[3] = {c[0] + 2 * fsin(now * 0.17f), c[1] + 1.2f, c[2] + 2};
	for (int j = 0; j < 3; j++) at[j] += (to[j] - at[j]) * (at[1] ? 0.04f : 1);
	camera_look(eye, at, 1.4f, 0.3f, 420);
}

void tour_world(void) {
	dl_reg(FOG_R | FOG_G << 8 | FOG_B << 16, GS_FOGCOL);
	dl_clear(FOG_R, FOG_G, FOG_B);
	camera_consts(40, 330);
	world_sky();
	world_land(240);
	world_sea(now);
	world_foam(now);
	world_tufts(45);
}

void tour_end(const char *label) {
	static u32 mark;
	static int fps;
	char s[64];
	float k = video.field ? 0.5f : 1;
	hud_begin();
	float x = frame_no * 2 % video.width; // a bar that shows an uneven rate
	rect(x, 0, x + 6, 6 * k, rgba(255, 255, 255, 128), BLEND_MIX);
	text(24, 20 * k, 0.8f, rgba(255, 244, 220, 124), label);
	sprintf(s, "%d TRIS  %d FPS  FRAME %d", tris_drawn, fps, frame_no);
	text(24, 42 * k, 0.6f, rgba(220, 240, 255, 110), s);
	frame_end();
	now += video.pal ? 1 / 50.0f : 1 / 60.0f;
	if (frame_no % 60 == 0) {
		u32 v = vblanks;
		fps = (video.pal ? 50 : 60) * 60 / (int)(v - mark ? v - mark : 1);
		mark = v;
	}
}
