// Fill rate: the cape under sixteen screens of blended texture, and smoke
// close to the eye.
#include "tour.h"

int main(void) {
	static const Video v = {.width = 512, .height = 448, .psm = PSMCT32, .zpsm = PSMZ24};
	tour_start(&v);
	for (;;) {
		tour_camera(0.6f);
		tour_world();
		// Mist: whole screens of cloud and foam, drifting.
		hud_begin();
		for (int i = 0; i < 12; i++) {
			const Texture *t = i % 3 == 0 ? &tx_cloud : i % 3 == 1 ? &tx_puff : &tx_foam;
			float u = 20 + 16 * fsin(now * (0.3f + 0.05f * i) + i), w = t->w * 0.6f;
			sprite(t, 0, 0, 512, 448, u, 4 + i, u + w - 20, 4 + i + t->h * 0.7f, rgba(120, 122, 130, 14 + 3 * (i & 3)), i % 4 == 3 ? BLEND_ADD : BLEND_MIX);
		}
		rect(0, 0, 512, 448, rgba(20, 10, 0, 40), BLEND_SUB);
		// Smoke rolling past, each puff a large part of the screen.
		draw_state(PRIM_SPRITE | PRIM_ABE, &tx_puff, BLEND_MIX, TEST_Z, 0);
		dl_consts(0, cam.clip, 4);
		Batch b = batch(POINTS, 48);
		for (int i = 0; i < 48; i++) {
			float t = now * 0.35f + i * 0.0208f, d = 24 * (1 - (t - (int)t)) + 0.8f, s = fsin(i * 2.4f) * 0.6f * d;
			b.pos[i][0] = cam.eye[0] + cam.dir[0] * d - cam.dir[2] * s;
			b.pos[i][1] = cam.eye[1] + cam.dir[1] * d + 0.4f * d * fsin(i * 1.7f);
			b.pos[i][2] = cam.eye[2] + cam.dir[2] * d + cam.dir[0] * s;
			b.pos[i][3] = 1.2f + 0.2f * d;
			b.color[i] = rgba(150, 146, 150, 30 * fclamp((d - 0.8f) / 3, 0, 1) * fclamp((24 - d) / 6, 0, 1));
			b.uv[i * 4] = b.uv[i * 4 + 1] = 0, b.uv[i * 4 + 2] = b.uv[i * 4 + 3] = 4096;
		}
		batch_done(&b);
		tour_end("FILL: 16 SCREENS OF ALPHA");
	}
}
