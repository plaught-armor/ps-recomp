// Drawing into textures: a shadow map cast on the ground, bloom from the
// finished frame through two smaller copies, and heat haze that reads the
// frame it draws to.
#include "tour.h"

#define SMALL_W 256
#define SMALL_H 224
#define TINY_W 128
#define TINY_H 128
#define SHADOW 256
static int shadow_page, small_page, tiny_page;

static Texture target_texture(int page, int w, int h, int psm, int lw, int lh) {
	Texture t = {.w = w, .h = h};
	t.tex0 = page * 32 | (u64)(w / 64) << 14 | (u64)psm << 20 | (u64)lw << 26 | (u64)lh << 30 | (u64)1 << 34;
	t.tex1 = 1 << 5 | 1 << 6;
	return t;
}

// A whole copy of t into the current target, w by h. UV has no sign, so a
// copy that starts left of or above the texture starts that much later.
static void copy(const Texture *t, int w, int h, float u, float v, float du, float dv, u32 color, u64 alpha) {
	int x = (2048 - w / 2) * 16, y = (2048 - h / 2) * 16, x1 = x + w * 16, y1 = y + h * 16;
	if (u < 0) x -= (int)(u * 16 * w / du), du += u, u = 0;
	if (v < 0) y -= (int)(v * 16 * h / dv), dv += v, v = 0;
	u64 r[] = {
		0, GS_TEXFLUSH, t->tex0, GS_TEX0_1, t->tex1, GS_TEX1_1, 5, GS_CLAMP_1, alpha, GS_ALPHA_1, TEST_ZALWAYS, GS_TEST_1,
		PRIM_SPRITE | PRIM_TME | PRIM_FST | PRIM_ABE, GS_PRIM, color, GS_RGBAQ,
		(int)(u * 16) | (u64)(int)(v * 16) << 16, GS_UV, x | (u64)y << 16, GS_XYZ2,
		(int)((u + du) * 16) | (u64)(int)((v + dv) * 16) << 16, GS_UV, x1 | (u64)y1 << 16, GS_XYZ2,
		0, GS_CLAMP_1,
	};
	dl_regs(r, 13);
}
#define COPY ALPHA(0, 2, 2, 2, 128)

static Mesh *casters[4];
static void caster_place(int i, mat4 m) {
	float a = i * PI / 3 + 0.3f;
	mat_place(m, 6.5f * fsin(a), 0, 6.5f * fcos(a), a, 1);
}

static void casters_draw(int lit) {
	static const float stone[4] = {1, 0.97f, 0.92f, 128}, black[4] = {0, 0, 0, 128};
	mat4 m;
	for (int i = 0; i < 6; i++) {
		caster_place(i, m);
		draw_lit(casters[i & 1], m, lit ? stone : black);
	}
	static const float gold[4] = {1.5f, 1.1f, 0.5f, 128};
	mat_place(m, 0, 2.2f, 0, now, 1.3f);
	mat_rot_x(m, now * 0.7f);
	draw_lit(casters[2], m, lit ? gold : black);
	for (int i = 0; i < 5; i++) {
		mat_place(m, 3.4f * fsin(now * 0.8f + i * 1.2566f), 0.4f + 1.2f * (1 + fsin(now * 1.7f + i)), 3.4f * fcos(now * 0.8f + i * 1.2566f), now * 2 + i, 1.4f);
		draw_lit(casters[3], m, lit ? gold : black);
	}
}

int main(void) {
	static const Video v = {.width = 512, .height = 448, .psm = PSMCT32, .zpsm = PSMZ24};
	tour_start(&v);
	shadow_page = vram_alloc(SHADOW * SHADOW * 4, 32) / 32;
	small_page = vram_alloc(SMALL_W * SMALL_H * 4, 32) / 32;
	tiny_page = vram_alloc(TINY_W * TINY_H * 4, 32) / 32;
	int tiny2 = vram_alloc(TINY_W * TINY_H * 4, 32) / 32;
	Texture shadow = target_texture(shadow_page, SHADOW, SHADOW, PSMCT32, 8, 8);
	Texture small = target_texture(small_page, SMALL_W, SMALL_H, PSMCT32, 8, 8);
	Texture tiny[2] = {target_texture(tiny_page, TINY_W, TINY_H, PSMCT32, 7, 7), target_texture(tiny2, TINY_W, TINY_H, PSMCT32, 7, 7)};
	casters[0] = pak_file("column.msh"), casters[1] = pak_file("arch.msh"), casters[2] = pak_file("knot.msh"), casters[3] = pak_file("shard.msh");
	const float light[3] = {SUN[0] * 40, SUN[1] * 62, SUN[2] * 40}, zero[3] = {0, 1, 0};
	for (;;) {
		dl_reg(FOG_R | FOG_G << 8 | FOG_B << 16, GS_FOGCOL);

		// 1. The casters from the sun, black with alpha on nothing.
		Video whole = video;
		video.width = SHADOW, video.height = SHADOW * 3 / 4; // square pixels for the camera
		camera_look(light, zero, 4.4f, 10, 100);
		video = whole;
		mat4 from_sun;
		for (int i = 0; i < 16; i++) from_sun[i / 4][i % 4] = cam.clip[i / 4][i % 4];
		dl_target(shadow_page, SHADOW, SHADOW, PSMCT32, 1);
		{
			int x = (2048 - SHADOW / 2) * 16;
			u64 r[] = {TEST_ZALWAYS, GS_TEST_1, PRIM_SPRITE, GS_PRIM, 0, GS_RGBAQ, x | x << 16, GS_XYZ2, (x + SHADOW * 16) | (x + SHADOW * 16) << 16, GS_XYZ2};
			dl_regs(r, 5);
		}
		camera_consts(1000, 2000);
		draw_state(PRIM_STRIP, &tx_cloth, 0, TEST_ZALWAYS, 0);
		casters_draw(0);

		// 2. The scene, the shadow laid on a grid of the ground.
		dl_back();
		dl_clear(FOG_R, FOG_G, FOG_B);
		float a = now * 0.25f, eye[3] = {13 * fsin(a), 5.5f + 2 * fsin(now * 0.3f), 13 * fcos(a)}, at[3] = {0, 1.6f, 0};
		camera_look(eye, at, 1.5f, 0.3f, 420);
		camera_consts(30, 300);
		world_sky();
		mat4 id;
		mat_identity(id);
		for (int pass = 0; pass < 2; pass++) {
			if (pass) dl_reg(0, GS_TEXFLUSH), draw_state(PRIM_STRIP | PRIM_IIP | PRIM_ABE, &shadow, BLEND_MIX, TEST_Z, 0), dl_reg(5, GS_CLAMP_1);
			else draw_state(PRIM_STRIP | PRIM_IIP | PRIM_FGE, &tx_grass, 0, TEST_Z, 1);
			dl_consts(0, cam.clip, 4);
			int n = pass ? 20 : 32;
			float cell = pass ? 1 : 2.5f;
			for (int r = 0; r < n; r++) {
				Batch b = batch(PRELIT, (n + 1) * 2);
				for (int i = 0; i < (n + 1) * 2; i++) {
					vec4 p = {(i / 2 - n / 2) * cell, 0, (r + (i & 1) - n / 2) * cell, 1}, q;
					for (int j = 0; j < 3; j++) b.pos[i][j] = p[j];
					b.pos[i][3] = i < 2 ? 2048 : 0;
					if (pass) {
						mat_apply(q, from_sun, p);
						b.uv[i * 2] = fclamp((q[0] / q[3] * 2000 / SHADOW + 0.5f) * 4096, -4096, 8192);
						b.uv[i * 2 + 1] = fclamp((q[1] / q[3] * 2000 / SHADOW + 0.5f) * 4096, -4096, 8192);
						b.color[i] = rgba(20, 20, 40, 88);
					} else {
						b.uv[i * 2] = p[0] / 5 * 4096 * 0.8f, b.uv[i * 2 + 1] = p[2] / 5 * 4096 * 0.8f;
						if (p[0] / 5 * 0.8f > 7.9f) b.uv[i * 2] = 32767;
						if (p[2] / 5 * 0.8f > 7.9f) b.uv[i * 2 + 1] = 32767;
						b.color[i] = rgba(158, 146, 124, 128);
					}
				}
				batch_done(&b);
			}
			if (pass) dl_reg(0, GS_CLAMP_1);
		}
		draw_state(PRIM_STRIP | PRIM_IIP | PRIM_FGE, &tx_stone, 0, TEST_Z, 1);
		casters_draw(1);

		// 3. Haze: a band of the frame copied out, then drawn back bent.
		Texture frame = target_texture(fb_page[back], 512, 448, PSMCT32, 9, 9);
		Texture band = target_texture(small_page, 512, 112, PSMCT32, 9, 7);
		dl_target(small_page, 512, 112, PSMCT32, 1);
		copy(&frame, 512, 112, 0.5f, 150.5f, 512, 112, rgba(128, 128, 128, 128), COPY);
		dl_back();
		dl_reg(0, GS_TEXFLUSH);
		hud_begin();
		for (int y = 0; y < 28; y++) {
			float bend = 2.5f * (1 + fsin(now * 4 + y * 0.45f)) * fsin(PI * y / 28); // never left of the edge: UV has no sign
			sprite(&band, 0, 150 + y * 4, 512, 154 + y * 4, 0.5f + bend, 0.5f + y * 4, 512.5f + bend, 4.5f + y * 4, rgba(128, 128, 128, 128), COPY);
		}

		// 4. Bloom: half, quarter, less the dark, blurred both ways, added.
		dl_target(small_page, SMALL_W, SMALL_H, PSMCT32, 1);
		copy(&frame, SMALL_W, SMALL_H, 0.5f, 0.5f, 512, 448, rgba(128, 128, 128, 128), COPY);
		dl_target(tiny_page, TINY_W, TINY_H, PSMCT32, 1);
		copy(&small, TINY_W, TINY_H, 0.5f, 0.5f, 256, 224, rgba(128, 128, 128, 128), COPY);
		{
			int x = (2048 - TINY_W / 2) * 16;
			u64 r[] = {ALPHA(1, 0, 2, 2, 200), GS_ALPHA_1, PRIM_SPRITE | PRIM_ABE, GS_PRIM, rgba(150, 146, 140, 128), GS_RGBAQ, x | x << 16, GS_XYZ2, (x + TINY_W * 16) | (x + TINY_W * 16) << 16, GS_XYZ2};
			dl_regs(r, 5);
		}
		for (int k = 0; k < 4; k++) {
			static const float off[5] = {0, -1.5f, 1.5f, -3.5f, 3.5f};
			static const int weight[5] = {40, 29, 29, 15, 15};
			dl_target(k & 1 ? tiny_page : tiny2, TINY_W, TINY_H, PSMCT32, 1);
			for (int i = 0; i < 5; i++)
				copy(&tiny[k & 1], TINY_W, TINY_H, k & 1 ? 0.5f : 0.5f + off[i], k & 1 ? 0.5f + off[i] : 0.5f, TINY_W, TINY_H, rgba(128, 128, 128, 128), ALPHA(0, 2, 2, i ? 1 : 2, weight[i]));
		}
		dl_back();
		dl_reg(0, GS_TEXFLUSH);
		hud_begin();
		sprite(&tiny[0], 0, 0, 512, 448, 0, 0, TINY_W, TINY_H, rgba(128, 128, 128, 128), ALPHA(0, 2, 2, 1, 150));
		tour_end("SHADOW MAP, HAZE AND BLOOM");
	}
}
