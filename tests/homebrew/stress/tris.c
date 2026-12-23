// Thirty thousand small lit textured triangles a frame, through VU1.
#include "tour.h"

int main(void) {
	static const Video v = {.width = 512, .height = 448, .psm = PSMCT32, .zpsm = PSMZ24};
	tour_start(&v);
	const Mesh *knot = pak_file("knot.msh");
	const Texture *skin[4] = {&tx_stone, &tx_rock, &tx_plaster, &tx_cloth};
	for (;;) {
		float eye[3] = {9 * fsin(now * 0.2f), 4 + 2 * fsin(now * 0.13f), -9 * fcos(now * 0.2f)}, at[3] = {0, 0, 0};
		camera_look(eye, at, 1.4f, 0.3f, 100);
		dl_reg(40 | 44 << 8 | 60 << 16, GS_FOGCOL);
		dl_clear(40, 44, 60);
		camera_consts(6, 34);
		for (int k = 0; k < 4; k++) {
			draw_state(PRIM_STRIP | PRIM_IIP | PRIM_FGE, skin[k], 0, TEST_Z, 1);
			for (int i = k; i < 14; i += 4) {
				float a = i * 2.39996f, r = 1.7f * fsqrt(i);
				const float tint[4] = {0.8f + 0.4f * fsin(i), 0.9f, 0.8f + 0.4f * fcos(i * 1.7f), 128};
				mat4 m;
				mat_place(m, r * fsin(a), 1.6f * fsin(now + i), r * fcos(a), now * 0.7f + i, 0.8f);
				mat_rot_x(m, now * 0.9f + i * 0.6f);
				draw_lit(knot, m, tint);
			}
		}
		tour_end("SMALL TRIANGLES");
	}
}
