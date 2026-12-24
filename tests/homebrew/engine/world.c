// See world.h.
#include "world.h"
#include <string.h>

Place place;
Texture tx_grass, tx_rock, tx_stone, tx_sea, tx_foam, tx_cloth, tx_plaster, tx_tuft, tx_puff, tx_glow, tx_cloud;
const float SUN[3] = {-0.40472f, 0.38449f, 0.82968f};
static const char *const prop_names[] = {
	"column.msh", "column_low.msh", "arch.msh", "stairs.msh", "block.msh", "rock.msh", "stack.msh", "tower.msh", "tower_stone.msh",
};
static Mesh *prop_mesh[9], *sky, *clouds, *foam;
static char *land;
static u32 (*land_index)[8];
static int chunks;
static const struct {
	int nx, nz;
	float x0, z0, cell;
	int pad[3];
	float h[];
} *hgt;

void world_load(void) {
	tx_grass = texture("grass.tex", -3.0f);
	tx_rock = texture("rock.tex", -3.6f);
	tx_stone = texture("stone.tex", -3.2f);
	tx_sea = texture("sea.tex", -5.4f);
	tx_foam = texture("foam.tex", -4.0f);
	tx_cloth = texture("cloth.tex", -2.4f);
	tx_plaster = texture("plaster.tex", -4.6f);
	tx_tuft = texture("tuft.tex", -3.6f);
	tx_puff = texture("puff.tex", -6);
	tx_glow = texture("glow.tex", -6);
	tx_cloud = texture("cloud.tex", -9);
	for (int i = 0; i < 9; i++) prop_mesh[i] = pak_file(prop_names[i]);
	sky = pak_file("sky.msh"), clouds = pak_file("clouds.msh"), foam = pak_file("foam.msh");
	land = pak_file("land.msh"), land_index = pak_file("land.idx");
	chunks = pak_size("land.idx") / 32;
	hgt = pak_file("height.bin");
	char *p = pak_file("place.bin");
	memcpy(&place, p, 32);
	p += 32;
	place.prop = (Prop *)p, p += sizeof(Prop) * place.props;
	place.solid = (Solid *)p, p += sizeof(Solid) * place.solids;
	place.shard = (float(*)[4])p, p += 16 * place.shards;
	place.path = (float(*)[4])p;
}

float land_height(float x, float z) {
	float u = fclamp((x - hgt->x0) / hgt->cell, 0, hgt->nx - 1.001f), v = fclamp((z - hgt->z0) / hgt->cell, 0, hgt->nz - 1.001f);
	int c = u, r = v;
	const float *h = hgt->h + r * hgt->nx + c;
	u -= c, v -= r;
	return (h[0] * (1 - u) + h[1] * u) * (1 - v) + (h[hgt->nx] * (1 - u) + h[hgt->nx + 1] * u) * v;
}

// The point in a box's own axes.
static void inside(const Solid *s, float x, float z, float *u, float *v) {
	float dx = x - s->x, dz = z - s->z;
	if (s->turn == 0) {
		*u = dx, *v = dz;
		return;
	}
	float sn = fsin(s->turn), cs = fcos(s->turn);
	*u = dx * cs - dz * sn, *v = dx * sn + dz * cs;
}

float ground_at(float x, float z, float y) {
	float g = land_height(x, z);
	for (int i = 0; i < place.solids; i++) {
		const Solid *s = &place.solid[i];
		float dx = x - s->x, dz = z - s->z, u, v;
		if (dx * dx + dz * dz > 32 || s->top > y + 0.55f || s->top < g) continue;
		if (s->kind == 0) {
			if (dx * dx + dz * dz < s->a * s->a) g = s->top;
		} else {
			inside(s, x, z, &u, &v);
			if (u > -s->a && u < s->a && v > -s->b && v < s->b) g = s->top;
		}
	}
	return g;
}

void push_out(float *p, float r) {
	for (int i = 0; i < place.solids; i++) {
		const Solid *s = &place.solid[i];
		float dx = p[0] - s->x, dz = p[2] - s->z, d2 = dx * dx + dz * dz;
		if (d2 > 40 || s->top <= p[1] + 0.55f || s->base > p[1] + 1.6f) continue;
		if (s->kind == 0) {
			float m = s->a + r;
			if (d2 < m * m && d2 > 1e-4f) {
				float d = fsqrt(d2);
				p[0] = s->x + dx / d * m, p[2] = s->z + dz / d * m;
			}
			continue;
		}
		float u, v;
		inside(s, p[0], p[2], &u, &v);
		float a = s->a + r, b = s->b + r;
		if (u <= -a || u >= a || v <= -b || v >= b) continue;
		float eu = u < 0 ? -a : a, ev = v < 0 ? -b : b;
		float ku = u < 0 ? u + a : a - u, kv = v < 0 ? v + b : b - v;
		if (ku < kv) u = eu; else v = ev;
		float sn = fsin(s->turn), cs = fcos(s->turn);
		p[0] = s->x + u * cs + v * sn, p[2] = s->z - u * sn + v * cs;
	}
}

void world_lights(void) {
	static const Lights l = {
		{{-0.40472f, 0.38449f, 0.82968f}, {0.3f, 0.93f, -0.2f}, {0.7f, -0.1f, -0.7f}},
		{{176, 142, 98}, {44, 52, 74}, {26, 24, 24}},
		{40, 42, 50, 128},
	};
	lights = l;
}

void world_sky(void) {
	mat4 m;
	mat_place(m, cam.eye[0], 0, cam.eye[2], 0, 1);
	draw_state(PRIM_STRIP | PRIM_IIP, NULL, 0, TEST_ZALWAYS, 0);
	draw_mesh(sky, m);
	static float drift;
	drift += 0.00006f;
	mat_place(m, cam.eye[0], 0, cam.eye[2], drift, 1);
	draw_state(PRIM_STRIP | PRIM_IIP | PRIM_ABE, &tx_cloud, BLEND_MIX, TEST_ZALWAYS, 0);
	draw_mesh(clouds, m);
	// the sun, over the clouds
	draw_state(PRIM_SPRITE | PRIM_ABE, &tx_glow, BLEND_ADD, TEST_ZALWAYS, 0);
	dl_consts(0, cam.clip, 4);
	Batch b = batch(POINTS, 2);
	for (int i = 0; i < 2; i++) {
		b.pos[i][0] = cam.eye[0] + SUN[0] * 340, b.pos[i][1] = cam.eye[1] * 0.3f + 128, b.pos[i][2] = cam.eye[2] + SUN[2] * 340;
		b.pos[i][3] = i ? 60 : 230;
		b.color[i] = i ? rgba(128, 118, 90, 128) : rgba(120, 88, 44, 90);
		b.uv[i * 4] = b.uv[i * 4 + 1] = 0, b.uv[i * 4 + 2] = b.uv[i * 4 + 3] = 4096;
	}
	batch_done(&b);
}

static u8 seen[512];

static void land_pass(int kind, mat4 id) {
	for (int i = 0; i < chunks; i++) {
		u32 at = seen[i] ? land_index[i][seen[i] == 1 ? 3 + kind : kind] : 0xffffffff; // the far chunks have every other point
		if (at != 0xffffffff) draw_mesh((Mesh *)(land + at), id);
	}
}

void world_land(float reach) {
	mat4 id;
	mat_identity(id);
	for (int i = 0; i < chunks; i++) {
		seen[i] = 0;
		for (int k = 0; k < 2; k++) {
			if (land_index[i][k] == 0xffffffff) continue;
			Mesh *m = (Mesh *)(land + land_index[i][k]);
			float dx = m->mid[0] - cam.eye[0], dz = m->mid[2] - cam.eye[2], d = fsqrt(dx * dx + dz * dz) - m->radius;
			if (d < reach && camera_sees(m->mid, m->radius)) seen[i] = d < 36 ? 3 : d < 60 ? 2 : 1;
		}
	}
	const int prim = PRIM_STRIP | PRIM_IIP | PRIM_FGE;
	draw_state(prim, &tx_grass, 0, TEST_Z, 1);
	land_pass(0, id);
	draw_state(prim, &tx_rock, 0, TEST_Z, 1);
	land_pass(1, id);
	static const float stone[4] = {1, 0.98f, 0.94f, 128}, dark[4] = {0.8f, 0.78f, 0.8f, 128};
	for (int pass = 0; pass < 3; pass++) { // stone, rock, plaster
		int begun = 0;
		for (int i = 0; i < place.props; i++) {
			const Prop *p = &place.prop[i];
			if ((p->mesh == 7 ? 2 : p->mesh == 5 || p->mesh == 6) != pass) continue;
			Mesh *m = prop_mesh[p->mesh];
			mat4 t;
			mat_place(t, p->x, p->y, p->z, p->turn, p->scale);
			vec4 mid = {m->mid[0], m->mid[1], m->mid[2], 1}, at;
			mat_apply(at, t, mid);
			float dx = at[0] - cam.eye[0], dz = at[2] - cam.eye[2];
			if ((dx * dx + dz * dz > reach * reach && p->mesh < 7) || !camera_sees(at, m->radius * p->scale)) continue;
			if (!begun) draw_state(prim, pass == 0 ? &tx_stone : pass == 1 ? &tx_rock : &tx_plaster, 0, TEST_Z, 1), begun = 1;
			draw_lit(m, t, pass == 1 ? dark : stone);
		}
	}
}

void world_tufts(float reach) {
	mat4 id;
	mat_identity(id);
	(void)reach;
	draw_state(PRIM_STRIP | PRIM_IIP | PRIM_FGE | PRIM_ABE, &tx_tuft, BLEND_MIX, TEST_Z | TEST_CUT(48), 1);
	for (int i = 0; i < chunks; i++)
		if (seen[i] == 3 && land_index[i][2] != 0xffffffff) draw_mesh((Mesh *)(land + land_index[i][2]), id);
}

void world_foam(float t) {
	mat4 id;
	mat_identity(id);
	draw_state(PRIM_STRIP | PRIM_IIP | PRIM_FGE | PRIM_ABE, &tx_foam, BLEND_MIX, TEST_Z, 0);
	draw_texcoords(fsin(t * 0.31f) * 0.2f, fsin(t * 0.7f) * 0.12f, 1);
	draw_mesh(foam, id);
}

// The sea: a fan of rows reaching out from under the camera, its waves summed
// by the EE every frame.
#define SEA_C 26
#define SEA_R 21
void world_sea(float t) {
	static float row[2][SEA_C][3];
	static u32 col[2][SEA_C];
	mat4 id;
	mat_identity(id);
	draw_state(PRIM_STRIP | PRIM_IIP | PRIM_FGE, &tx_sea, 0, TEST_Z, 1);
	draw_texcoords(t * 0.011f, t * 0.017f, 8);
	dl_consts(0, cam.clip, 4);
	float ex = cam.eye[0], ez = cam.eye[2], ey = cam.eye[1];
	float l = 1 / fsqrt(cam.dir[0] * cam.dir[0] + cam.dir[2] * cam.dir[2] + 1e-6f), fx = cam.dir[0] * l, fz = cam.dir[2] * l;
	float d = 1.5f;
	for (int r = 0; r < SEA_R; r++, d *= 1.33f) {
		float(*q)[3] = row[r & 1];
		float amp = fclamp(1 - d / 160, 0, 1);
		for (int c = 0; c < SEA_C; c++) {
			float s = (c / (SEA_C - 1.0f) - 0.5f) * 2.1f;
			float x = ex + (fx - fz * s) * d - fx * 2, z = ez + (fz + fx * s) * d - fz * 2;
			float w1 = x * 0.21f + z * 0.13f + t * 1.1f, w2 = z * 0.34f - x * 0.12f + t * 1.7f;
			float y = amp * (0.34f * fsin(w1) + 0.18f * fsin(w2));
			float nx = -amp * (0.071f * fcos(w1) - 0.022f * fcos(w2)), nz = -amp * (0.044f * fcos(w1) + 0.061f * fcos(w2));
			q[c][0] = x, q[c][1] = y, q[c][2] = z;
			float vx = x - ex, vy = y - ey, vz = z - ez, k = 1 / fsqrt(vx * vx + vy * vy + vz * vz + 1e-6f);
			vx *= k, vy *= k, vz *= k;
			float graze = 1 + vy;
			graze *= graze * graze;
			float up = vx * nx + vy + vz * nz; // mirrored about the wave's normal
			float g = fclamp((vx - 2 * up * nx) * SUN[0] + (vy - 2 * up) * SUN[1] + (vz - 2 * up * nz) * SUN[2], 0, 1);
			g *= g, g *= g, g *= g;
			float gg = g * g * 120 + g * 30;
			col[r & 1][c] = rgba(fclamp(22 + 82 * graze + gg, 0, 255), fclamp(58 + 58 * graze + gg * 0.82f, 0, 255), fclamp(76 + 58 * graze + gg * 0.5f, 0, 255), 128);
		}
		if (!r) continue;
		Batch b = batch(PRELIT, SEA_C * 2);
		float bx = (int)(ex / 96) * 96, bz = (int)(ez / 96) * 96;
		for (int c = 0; c < SEA_C; c++)
			for (int j = 0; j < 2; j++) {
				int i = c * 2 + j;
				const float *v = row[(r + j) & 1][c];
				b.pos[i][0] = v[0], b.pos[i][1] = v[1], b.pos[i][2] = v[2], b.pos[i][3] = c ? 0 : 2048;
				b.color[i] = col[(r + j) & 1][c];
				b.uv[i * 2] = fclamp((v[0] - bx) * (4096 / 96.0f), -32768, 32767);
				b.uv[i * 2 + 1] = fclamp((v[2] - bz) * (4096 / 96.0f), -32768, 32767);
			}
		batch_done(&b);
	}
}

void world_shadow(float x, float y, float z, float r, float strength) {
	mat4 id;
	mat_identity(id);
	draw_state(PRIM_STRIP | PRIM_ABE | PRIM_IIP, &tx_puff, BLEND_MIX, TEST_Z, 0);
	dl_consts(0, cam.clip, 4);
	Batch b = batch(PRELIT, 4 * 10);
	int n = 0;
	for (int j = 0; j < 4; j++)
		for (int i = 0; i < 5; i++)
			for (int k = 0; k < 2; k++, n++) {
				float px = x + (i / 2.0f - 1) * r, pz = z + ((j + k) / 2.0f - 1) * r;
				b.pos[n][0] = px, b.pos[n][1] = ground_at(px, pz, y) + 0.04f, b.pos[n][2] = pz, b.pos[n][3] = i ? 0 : 2048;
				b.color[n] = rgba(14, 14, 24, strength * 128);
				b.uv[n * 2] = i * 1024, b.uv[n * 2 + 1] = (j + k) * 1024;
			}
	batch_done(&b);
}
