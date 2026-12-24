// Windward Light: carry ten shards along a windy cliff to a dark lighthouse.
#include "../engine/world.h"
#include <libpad.h>
#include <string.h>
#include <stdio.h>

enum { S_WIND, S_SEA, S_STEP, S_JUMP, S_LAND, S_CHIME, S_HARP, S_PAD };
enum { M_TORSO, M_HOOD, M_FACE, M_THIGH, M_SHIN, M_BOOT, M_ARM, M_FORE, M_COUNT };
static const char *const part_names[M_COUNT] = {"torso.msh", "hood.msh", "face.msh", "thigh.msh", "shin.msh", "boot.msh", "arm.msh", "fore.msh"};
static Mesh *part[M_COUNT], *shard_mesh;

static enum { TITLE, PLAY, DONE } mode;
static float now; // seconds, a frame at a time
static float dt = 1 / 60.0f;
static int mode_time, stats;

static struct {
	float p[3], v[3], yaw, lean, phase, speed, air, land;
	int grounded, was_step;
	float safe[3];
} me;

typedef struct {
	int magic, version;
	u32 shards;
	int frames, best, lit;
	float x, z;
	int pad[8];
} Save;
static Save save = {.magic = 0x57494e44, .version = 1};
static Save loaded;

// ------------------------------------------------------------------- wind

static float gust(float x, float z) { // 0.4 .. 1.6, rolling in from the sea
	float a = now * 0.9f + x * 0.11f - z * 0.05f;
	return 1 + 0.38f * fsin(a) * fsin(a * 0.37f + 1) + 0.22f * fsin(a * 2.3f + 2);
}
static const float WIND[3] = {0.86f, 0.05f, 0.5f};

// ------------------------------------------------------------------ cloth

typedef struct {
	float p[3], q[3]; // where it is, and was
} Node;
#define CC 9
#define CR 9
#define SC 13
static Node cape[CR][CC], tail[2][SC];

static void node_step(Node *n, float lift, float drag, int seed) {
	float g = gust(n->p[0], n->p[2]);
	float flutter = fsin(now * 9 + seed * 1.3f) * 0.5f + fsin(now * 15.7f + seed * 2.1f) * 0.35f;
	float a[3] = {WIND[0] * 9 * g * lift + flutter * 2.4f * lift, -9 + lift * 5 * g + flutter * 3 * lift, WIND[2] * 9 * g * lift + flutter * 1.6f * lift};
	for (int i = 0; i < 3; i++) {
		float v = (n->p[i] - n->q[i]) * drag;
		n->q[i] = n->p[i];
		n->p[i] += v + a[i] * dt * dt;
	}
}
static void pull(Node *a, Node *b, float len, float wa, float wb) {
	float d[3] = {b->p[0] - a->p[0], b->p[1] - a->p[1], b->p[2] - a->p[2]};
	float l = fsqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2] + 1e-8f), k = (l - len) / l;
	for (int i = 0; i < 3; i++) a->p[i] += d[i] * k * wa, b->p[i] -= d[i] * k * wb;
}
static void keep_off_body(Node *n, float extra) { // a leaning column around the body
	float h = n->p[1] - me.p[1];
	if (h < 0.05f) n->p[1] = me.p[1] + 0.05f, h = 0.05f;
	if (h > 1.62f) return;
	float s = fsin(me.yaw), c = fcos(me.yaw), k = me.lean * fclamp(h - 0.9f, 0, 1);
	float dx = n->p[0] - me.p[0] - s * k, dz = n->p[2] - me.p[2] - c * k;
	float r = (h > 1.45f ? 0.14f : 0.23f) + extra, d2 = dx * dx + dz * dz;
	if (d2 < r * r && d2 > 1e-6f) {
		float d = r / fsqrt(d2);
		n->p[0] += dx * (d - 1), n->p[2] += dz * (d - 1);
	}
}

static void shoulders(mat4 torso, int col, float *out) {
	float a = (col / (CC - 1.0f) - 0.5f) * 3.7f; // round the back, from arm to arm
	vec4 l = {fsin(a) * 0.23f, 0.47f - 0.05f * (a > 0 ? a : -a), -fcos(a) * 0.17f, 1}, w;
	mat_apply(w, torso, l);
	out[0] = w[0], out[1] = w[1], out[2] = w[2];
}
static void cloth_reset(mat4 torso) {
	for (int r = 0; r < CR; r++)
		for (int c = 0; c < CC; c++) {
			shoulders(torso, c, cape[r][c].p);
			cape[r][c].p[1] -= r * 0.13f;
			memcpy(cape[r][c].q, cape[r][c].p, 12);
		}
	for (int t = 0; t < 2; t++)
		for (int i = 0; i < SC; i++) {
			shoulders(torso, CC / 2, tail[t][i].p);
			tail[t][i].p[0] += i * 0.1f;
			memcpy(tail[t][i].q, tail[t][i].p, 12);
		}
}
static void cloth_step(mat4 torso) {
	for (int r = 1; r < CR; r++)
		for (int c = 0; c < CC; c++) node_step(&cape[r][c], 0.35f + 0.07f * r, 0.965f, r * 2 + c);
	for (int t = 0; t < 2; t++)
		for (int i = 1; i < SC; i++) node_step(&tail[t][i], 1.15f + 0.25f * t, 0.955f, i * 2 + t * 5);
	for (int c = 0; c < CC; c++) shoulders(torso, c, cape[0][c].p);
	for (int k = 0; k < 4; k++) {
		for (int r = 0; r < CR; r++)
			for (int c = 0; c < CC; c++) {
				if (r + 1 < CR) pull(&cape[r][c], &cape[r + 1][c], 0.128f, r ? 0.5f : 0, r ? 0.5f : 1);
				if (c + 1 < CC && r) pull(&cape[r][c], &cape[r][c + 1], 0.085f + 0.011f * r, 0.5f, 0.5f);
			}
		if (k & 1)
			for (int r = 1; r < CR; r++)
				for (int c = 0; c < CC; c++) {
					float high = cape[0][c].p[1] - 0.012f * r * r; // it billows to the level, not overhead
					if (cape[r][c].p[1] > high) cape[r][c].p[1] = high;
					keep_off_body(&cape[r][c], 0.03f);
				}
	}
	for (int t = 0; t < 2; t++) {
		vec4 l = {t ? 0.07f : -0.05f, 0.56f, -0.1f, 1}, w;
		mat_apply(w, torso, l);
		memcpy(tail[t][0].p, w, 12);
		for (int k = 0; k < 5; k++)
			for (int i = 0; i + 1 < SC; i++) pull(&tail[t][i], &tail[t][i + 1], 0.115f - 0.012f * t, i ? 0.5f : 0, i ? 0.5f : 1);
		for (int i = 2; i < SC; i++) {
			if (tail[t][i].p[1] > w[1] + 0.25f) tail[t][i].p[1] = w[1] + 0.25f;
			keep_off_body(&tail[t][i], 0.09f);
		}
	}
}

// Rows of points as strips with a normal a point, turned to the camera.
static void draw_sheet(const float *p, int stride, int rows, int cols, const float *tint, float ut, float vt) {
	mat4 id;
	mat_identity(id);
	float c[11][4] __attribute__((aligned(16)));
	mat_mul((float(*)[4])c, cam.clip, id);
	for (int a = 0; a < 3; a++)
		for (int l = 0; l < 4; l++) c[4 + a][l] = l < 3 ? lights.dir[l][a] / 127 : 0;
	for (int l = 0; l < 4; l++) {
		const float *s = l < 3 ? lights.color[l] : lights.ambient;
		for (int i = 0; i < 4; i++) c[7 + l][i] = i < 3 ? s[i] * tint[i] : l < 3 ? 0 : 128;
	}
	dl_consts(0, c, 11);
#define P(r, c) (p + ((r)*cols + (c)) * stride)
	static u32 nrm[CR][SC];
	for (int r = 0; r < rows; r++)
		for (int k = 0; k < cols; k++) {
			const float *a = P(r, k > 0 ? k - 1 : 0), *b = P(r, k < cols - 1 ? k + 1 : k), *d = P(r > 0 ? r - 1 : 0, k), *e = P(r < rows - 1 ? r + 1 : r, k), *o = P(r, k);
			float u[3] = {b[0] - a[0], b[1] - a[1], b[2] - a[2]}, v[3] = {e[0] - d[0], e[1] - d[1], e[2] - d[2]};
			float n[3] = {u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0]};
			float q = 1 / fsqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2] + 1e-12f);
			if (n[0] * (cam.eye[0] - o[0]) + n[1] * (cam.eye[1] - o[1]) + n[2] * (cam.eye[2] - o[2]) < 0) q = -q;
			nrm[r][k] = normal8(n[0] * q, n[1] * q, n[2] * q);
		}
	for (int r = 0; r + 1 < rows; r++) {
		Batch b = batch(LIT, cols * 2);
		for (int k = 0; k < cols; k++)
			for (int j = 0; j < 2; j++) {
				int i = k * 2 + j;
				const float *s = P(r + j, k);
				b.pos[i][0] = s[0], b.pos[i][1] = s[1], b.pos[i][2] = s[2], b.pos[i][3] = k ? 0 : 2048;
				b.color[i] = nrm[r + j][k];
				b.uv[i * 2] = k * ut * 4096, b.uv[i * 2 + 1] = (r + j) * vt * 4096;
			}
		batch_done(&b);
	}
}

// --------------------------------------------------------------- traveller

static const float SKIN[4] = {0.42f, 0.34f, 0.30f, 128}, TUNIC[4] = {0.62f, 0.55f, 0.44f, 128}, CAPE[4] = {0.27f, 0.34f, 0.44f, 128},
	LEATHER[4] = {0.36f, 0.27f, 0.21f, 128}, SCARF[4] = {1.45f, 0.62f, 0.16f, 128};

static void joint(mat4 out, mat4 parent, float x, float y, float z, float rx, float rz) {
	memcpy(out, parent, sizeof(mat4));
	mat_move(out, x, y, z);
	if (rz) mat_rot_z(out, rz);
	if (rx) mat_rot_x(out, rx);
}

static void body_pose(mat4 torso, mat4 hips) {
	float run = fclamp(me.speed / 6.2f, 0, 1), s = fsin(me.phase);
	float bob = me.grounded ? run * 0.055f * fsin(me.phase * 2 + 0.7f) + (1 - run) * 0.008f * fsin(now * 1.7f) : 0;
	mat4 root;
	mat_place(root, me.p[0], me.p[1] + 0.88f + bob - me.land * 0.16f, me.p[2], me.yaw, 1);
	joint(hips, root, 0, 0, 0, 0, 0);
	mat_rot_y(hips, run * 0.16f * s);
	joint(torso, root, 0, 0.02f, 0, me.lean + me.land * 0.35f, 0);
	mat_rot_y(torso, -run * 0.2f * s);
}

static void draw_me(mat4 torso, mat4 hips) {
	const int prim = PRIM_STRIP | PRIM_IIP | PRIM_FGE;
	float run = fclamp(me.speed / 6.2f, 0, 1);
	mat4 m, n;
	draw_state(prim, &tx_cloth, 0, TEST_Z, 1);
	draw_lit(part[M_TORSO], torso, TUNIC);
	joint(m, torso, 0, 0.55f, 0.01f, -me.lean * 0.7f + 0.03f * fsin(now * 1.3f), 0);
	draw_lit(part[M_FACE], m, SKIN);
	draw_lit(part[M_HOOD], m, CAPE);
	for (int side = -1; side < 2; side += 2) {
		float s = fsin(me.phase + (side > 0 ? PI : 0)), c = fcos(me.phase + (side > 0 ? PI : 0));
		float thigh = -run * 0.82f * s - run * 0.18f, knee = run * (0.55f + 0.75f * fclamp(c, -0.4f, 1)) + 0.05f;
		if (!me.grounded) thigh = side > 0 ? -0.95f : 0.15f, knee = side > 0 ? 1.2f : 0.55f;
		thigh -= me.land * 0.5f, knee += me.land * 0.9f;
		joint(m, hips, side * 0.1f, -0.03f, 0, thigh, 0);
		draw_lit(part[M_THIGH], m, TUNIC);
		joint(n, m, 0, -0.41f, 0, knee, 0);
		draw_lit(part[M_SHIN], n, TUNIC);
		draw_lit(part[M_BOOT], n, LEATHER);
		float arm = run * 0.75f * s + 0.05f, elbow = -run * 1.1f - 0.18f;
		if (!me.grounded) arm = -0.6f, elbow = -0.5f;
		joint(m, torso, side * 0.21f, 0.42f, 0, arm, side * (0.16f + (me.grounded ? 0 : 0.7f)));
		draw_lit(part[M_ARM], m, TUNIC);
		joint(n, m, 0, -0.28f, 0, elbow, 0);
		draw_lit(part[M_FORE], n, LEATHER);
	}
	draw_sheet(cape[0][0].p, 6, CR, CC, CAPE, 0.3f, 0.3f);
	// The scarf: a ring at the neck and two tails.
	float ring[3][9][3];
	for (int r = 0; r < 3; r++)
		for (int i = 0; i < 9; i++) {
			float a = i * PI / 4, k = r == 1 ? 0.135f : 0.1f;
			vec4 l = {fsin(a) * k, 0.52f + r * 0.055f + 0.02f * fcos(a), fcos(a) * k * 0.95f, 1}, w;
			mat_apply(w, torso, l);
			memcpy(ring[r][i], w, 12);
		}
	draw_sheet(ring[0][0], 3, 3, 9, SCARF, 0.25f, 0.3f);
	for (int t = 0; t < 2; t++) {
		static float rib[2][SC][3];
		for (int i = 0; i < SC; i++) {
			float w = 0.075f + 0.02f * fsin(i * 0.9f + now * 5), tw = fsin(now * 3.1f + i * 0.45f + t) * 0.5f;
			for (int k = 0; k < 2; k++) {
				float e = k ? w : -w;
				rib[k][i][0] = tail[t][i].p[0] + e * tw * 0.5f, rib[k][i][1] = tail[t][i].p[1] + e, rib[k][i][2] = tail[t][i].p[2] + e * tw;
			}
		}
		draw_sheet(rib[0][0], 3, 2, SC, SCARF, 0.4f, 0.5f);
	}
}

// --------------------------------------------------------------- particles

typedef struct {
	float p[3], v[3], life, span, size;
	u32 color; // its alpha at the middle of its life
	int glow;
} Mote;
#define MOTES 220
static Mote motes[MOTES];
static int mote_next;

static void mote(float x, float y, float z, float vx, float vy, float vz, float span, float size, u32 color, int glow) {
	motes[mote_next] = (Mote){{x, y, z}, {vx, vy, vz}, 0, span, size, color, glow};
	mote_next = (mote_next + 1) % MOTES;
}
static void motes_step(void) {
	float g = gust(me.p[0], me.p[2]);
	if (frame_no % 2 == 0) { // seeds on the wind
		float x = me.p[0] + frand() * 26 - 18, z = me.p[2] + frand() * 26 - 16;
		mote(x, land_height(x, z) + 0.4f + frand() * 3.2f, z, WIND[0] * 5 * g, 0.2f, WIND[2] * 5 * g, 2.6f, 0.035f + 0.03f * frand(), rgba(250, 236, 200, 90), 0);
	}
	if (frame_no % 5 == 0) { // spray under the cliff
		float z = me.p[2] - 25 + frand() * 80, x = -34 + frand() * 6;
		while (x < 10 && land_height(x, z) < -0.3f) x += 0.7f;
		mote(x - 0.8f, 0.4f, z, 0.6f, 3 + 2.5f * frand(), 0.3f, 1.4f, 1.6f + frand(), rgba(236, 240, 244, 60), 0);
	}
	for (int i = 0; i < MOTES; i++) {
		Mote *m = &motes[i];
		if (m->life >= m->span) continue;
		m->life += dt;
		for (int k = 0; k < 3; k++) m->p[k] += m->v[k] * dt;
		if (m->size > 0.5f) m->v[1] -= 4 * dt, m->size += 1.1f * dt;
	}
}
static void motes_draw(void) {
	for (int glow = 0; glow < 2; glow++) {
		int begun = 0;
		for (int i = 0; i < MOTES;) {
			Batch b;
			int n = 0;
			for (; i < MOTES && n < 50; i++) {
				Mote *m = &motes[i];
				if (m->life >= m->span || m->glow != glow || m->span == 0) continue;
				// fades out before it can fill the screen
				float away = 0;
				for (int k = 0; k < 3; k++) away += (m->p[k] - cam.eye[k]) * cam.dir[k];
				float near = fclamp((away - 1) / (1 + m->size), 0, 1);
				if (near <= 0) continue;
				if (!begun) {
					draw_state(PRIM_SPRITE | PRIM_ABE | (glow ? 0 : PRIM_FGE), glow ? &tx_glow : &tx_puff, glow ? BLEND_ADD : BLEND_MIX, TEST_Z, 0);
					dl_consts(0, cam.clip, 4);
					begun = 1;
				}
				if (!n) b = batch(POINTS, 50);
				float a = m->life / m->span;
				a = 4 * a * (1 - a);
				memcpy(b.pos[n], m->p, 12);
				b.pos[n][3] = m->size;
				b.color[n] = (m->color & 0xffffff) | (u32)((m->color >> 24) * a * near) << 24;
				b.uv[n * 4] = b.uv[n * 4 + 1] = 0, b.uv[n * 4 + 2] = b.uv[n * 4 + 3] = 4096;
				n++;
			}
			if (n) b.n = n, batch_done(&b);
		}
	}
}

static void draw_glow(float x, float y, float z, float size, u32 color) { // state set by the caller
	Batch b = batch(POINTS, 1);
	b.pos[0][0] = x, b.pos[0][1] = y, b.pos[0][2] = z, b.pos[0][3] = size;
	b.color[0] = color;
	b.uv[0] = b.uv[1] = 0, b.uv[2] = b.uv[3] = 4096;
	batch_done(&b);
}

static void draw_shards(void) {
	static const float gold[4] = {1.6f, 1.25f, 0.6f, 128};
	draw_state(PRIM_STRIP | PRIM_IIP | PRIM_FGE, &tx_cloth, 0, TEST_Z, 1);
	for (int i = 0; i < place.shards; i++) {
		const float *s = place.shard[i];
		if (save.shards >> i & 1 || !camera_sees(s, 1)) continue;
		mat4 m;
		mat_place(m, s[0], s[1] + 0.12f * fsin(now * 2 + i), s[2], now * 1.6f + i, 1);
		draw_lit(shard_mesh, m, gold);
	}
	draw_state(PRIM_SPRITE | PRIM_ABE, &tx_glow, BLEND_ADD, TEST_Z, 0);
	dl_consts(0, cam.clip, 4);
	for (int i = 0; i < place.shards; i++) {
		const float *s = place.shard[i];
		if (save.shards >> i & 1 || !camera_sees(s, 2)) continue;
		draw_glow(s[0], s[1] + 0.12f * fsin(now * 2 + i), s[2], 1.3f + 0.12f * fsin(now * 5 + i), rgba(128, 92, 40, 80));
	}
}

static void draw_gulls(void) {
	mat4 id;
	mat_identity(id);
	draw_state(PRIM_STRIP | PRIM_IIP | PRIM_FGE, &tx_cloth, 0, TEST_Z, 1);
	dl_consts(0, cam.clip, 4);
	Batch b = batch(PRELIT, 7 * 6);
	int n = 0;
	for (int g = 0; g < 7; g++) {
		float a = now * (0.16f + 0.02f * g) + g * 1.9f, r = 13 + 3 * g;
		float x = me.p[0] - 22 + r * fsin(a), z = me.p[2] + 26 + r * fcos(a), y = 21 + 2 * g + 2 * fsin(a * 1.7f);
		float fx = fcos(a), fz = -fsin(a), flap = 0.45f * fsin(now * 7 + g * 2) * fclamp(fsin(now * 0.7f + g) + 0.4f, 0, 1) + 0.15f;
		static const float shape[6][3] = {{-1.1f, 1, -0.25f}, {-0.45f, 0.35f, 0.18f}, {-0.45f, 0.3f, -0.2f}, {0, 0, 0.3f}, {0, 0, -0.35f}, {0, 0, 0}};
		(void)shape;
		// left tip, left root front and back, right root, right tip as one strip
		const float w[6][3] = {{-1.15f, 1, -0.2f}, {-0.1f, 0, 0.28f}, {-0.1f, 0, -0.25f}, {0.1f, 0, 0.28f}, {0.1f, 0, -0.25f}, {1.15f, 1, -0.2f}};
		for (int i = 0; i < 6; i++, n++) {
			b.pos[n][0] = x + fz * -w[i][0] + fx * w[i][2], b.pos[n][1] = y + w[i][1] * flap, b.pos[n][2] = z + fx * w[i][0] + fz * w[i][2];
			b.pos[n][3] = i < 2 ? 2048 : 0;
			b.color[n] = i == 0 || i == 5 ? rgba(70, 70, 78, 128) : rgba(136, 134, 132, 128);
			b.uv[n * 2] = b.uv[n * 2 + 1] = 0;
		}
	}
	batch_done(&b);
}

static void draw_lamp(float power) {
	float x = place.lamp[0], y = place.lamp[1] + 18.9f, z = place.lamp[2];
	draw_state(PRIM_SPRITE | PRIM_ABE, &tx_glow, BLEND_ADD, TEST_Z, 0);
	dl_consts(0, cam.clip, 4);
	draw_glow(x, y, z, 7 * power, rgba(128, 112, 70, 100 * power));
	draw_glow(x, y, z, 26 * power, rgba(110, 84, 44, 46 * power));
	draw_state(PRIM_STRIP | PRIM_ABE | PRIM_IIP, &tx_glow, BLEND_ADD, TEST_Z, 0);
	dl_consts(0, cam.clip, 4);
	Batch b = batch(PRELIT, 32);
	int n = 0;
	for (int k = 0; k < 4; k++) { // two beams, each an upright and a flat blade
		float a = now * 0.8f + (k >> 1) * PI, s = fsin(a), c = fcos(a);
		for (int i = 0; i < 4; i++)
			for (int j = 0; j < 2; j++, n++) {
				float d = i * 22.0f, w = (j ? 1 : -1) * (0.5f + i * 2.2f);
				b.pos[n][0] = x + s * d + (k & 1 ? c * w : 0), b.pos[n][1] = y + (k & 1 ? 0 : w) - d * 0.06f, b.pos[n][2] = z + c * d - (k & 1 ? s * w : 0);
				b.pos[n][3] = i ? 0 : 2048;
				b.color[n] = rgba(128, 112, 74, (3 - i) * 24 * power);
				b.uv[n * 2] = 2048, b.uv[n * 2 + 1] = j * 4096;
			}
	}
	batch_done(&b);
}

// ----------------------------------------------------------------- playing

static float view_yaw, view_pitch = 0.22f, view[3];

static void me_place(float x, float z) {
	me.p[0] = x, me.p[2] = z, me.p[1] = ground_at(x, z, 1000);
	me.p[1] = land_height(x, z);
	memset(me.v, 0, sizeof me.v);
	memcpy(me.safe, me.p, 12);
	me.grounded = 1;
	mat4 t, h;
	body_pose(t, h);
	cloth_reset(t);
}

static void toward(float *a, float b, float rate) { // an angle, the short way
	float d = b - *a;
	while (d > PI) d -= 2 * PI;
	while (d < -PI) d += 2 * PI;
	*a += d * rate;
}

static float atan2_(float y, float x) { // to about 0.005
	float ax = x < 0 ? -x : x, ay = y < 0 ? -y : y;
	if (ax + ay < 1e-6f) return 0;
	float r = ay > ax ? ax / ay : ay / ax, a = r * (0.9724f - 0.1919f * r * r);
	if (ay > ax) a = PI / 2 - a;
	if (x < 0) a = PI - a;
	return y < 0 ? -a : a;
}

static void me_step(float mx, float my, int jump) {
	float s = fsin(view_yaw), c = fcos(view_yaw);
	// forward is (s, c); right of it is (-c, s)
	float wx = s * -my - c * mx, wz = c * -my + s * mx, push = fsqrt(wx * wx + wz * wz);
	if (push > 1) wx /= push, wz /= push, push = 1;
	float grip = me.grounded ? 0.16f : 0.05f, top = 6.2f;
	me.v[0] += (wx * top - me.v[0]) * grip, me.v[2] += (wz * top - me.v[2]) * grip;
	me.speed = fsqrt(me.v[0] * me.v[0] + me.v[2] * me.v[2]);
	if (push > 0.08f) toward(&me.yaw, atan2_(wx, wz), me.grounded ? 0.2f : 0.08f);
	me.lean += (me.speed * 0.05f - me.lean) * 0.12f;
	me.land *= 0.86f;
	if (me.grounded && jump) {
		me.v[1] = 7.4f, me.grounded = 0, me.air = 0;
		sound_play(S_JUMP, 0.35f, 0, 1);
	}
	for (int i = 0; i < 3; i++) me.p[i] += me.v[i] * dt;
	push_out(me.p, 0.3f);
	// Too steep to climb: the cliff's face, and the hill's.
	float h = land_height(me.p[0], me.p[2]);
	float gx = (land_height(me.p[0] + 0.5f, me.p[2]) - land_height(me.p[0] - 0.5f, me.p[2])), gz = (land_height(me.p[0], me.p[2] + 0.5f) - land_height(me.p[0], me.p[2] - 0.5f));
	if (gx * gx + gz * gz > 1.6f && me.p[1] < h + 0.3f) me.v[0] -= gx * 14 * dt, me.v[2] -= gz * 14 * dt, me.p[0] -= gx * 3 * dt, me.p[2] -= gz * 3 * dt;
	me.p[0] = fclamp(me.p[0], -29, 62), me.p[2] = fclamp(me.p[2], -28, 312);
	float g = ground_at(me.p[0], me.p[2], me.p[1]);
	if (me.grounded) {
		if (g < me.p[1] - 0.6f) me.grounded = 0, me.air = 0;
		else me.p[1] = g, me.v[1] = 0;
	}
	if (!me.grounded) {
		me.v[1] -= 19 * dt;
		me.air += dt;
		if (me.p[1] <= g && me.v[1] <= 0) {
			me.p[1] = g, me.grounded = 1;
			me.land = fclamp(-me.v[1] / 12, 0, 1);
			me.v[1] = 0;
			if (me.air > 0.25f) {
				sound_play(S_LAND, 0.3f + me.land * 0.4f, 0, 1);
				for (int i = 0; i < 7; i++) mote(me.p[0], g + 0.1f, me.p[2], frand() * 2 - 1, 0.4f + frand() * 0.4f, frand() * 2 - 1, 0.6f, 0.3f, rgba(170, 156, 130, 50), 0);
			}
		}
	}
	if (me.grounded) {
		float was = me.phase;
		me.phase += me.speed * 1.62f * dt;
		if (me.speed > 1 && (int)(was / PI) != (int)(me.phase / PI)) {
			sound_play(S_STEP, 0.16f + 0.05f * frand(), (int)(me.phase / PI) & 1 ? 0.15f : -0.15f, 0.9f + 0.25f * frand());
			mote(me.p[0], g + 0.08f, me.p[2], WIND[0], 0.4f, WIND[2], 0.5f, 0.24f, rgba(170, 156, 130, 36), 0);
		}
		if (me.phase > 200 * PI) me.phase -= 200 * PI;
		if (me.p[1] > 6 && frame_no % 30 == 0) memcpy(me.safe, me.p, 12);
	}
	if (me.p[1] < 0.3f) { // the sea gives the traveller back
		for (int i = 0; i < 14; i++) mote(me.p[0], 0.3f, me.p[2], frand() * 3 - 1.5f, 3 + frand() * 3, frand() * 3 - 1.5f, 1, 0.9f, rgba(240, 244, 248, 90), 0);
		sound_play(S_LAND, 0.8f, 0, 0.7f);
		float yaw = me.yaw;
		// back onto the trail, by the nearest of its points
		int best = 0;
		float bd = 1e9f;
		for (int i = 0; i < place.trail; i++) {
			float dx = place.path[i][0] - me.safe[0], dz = place.path[i][2] - me.safe[2], d = dx * dx + dz * dz;
			if (d < bd) bd = d, best = i;
		}
		me_place(place.path[best][0], place.path[best][2]);
		me.yaw = yaw;
	}
}

static void view_step(int follow) {
	if (follow) {
		view_yaw -= input.rx * 0.045f;
		view_pitch = fclamp(view_pitch + input.ry * 0.03f, -0.25f, 0.9f);
		if (!input.rx && me.speed > 1.5f) toward(&view_yaw, me.yaw, 0.012f);
	}
	float s = fsin(view_yaw), c = fcos(view_yaw), cp = fcos(view_pitch), d = 4.9f;
	float want[3] = {me.p[0] - s * d * cp, me.p[1] + 1.5f + d * fsin(view_pitch), me.p[2] - c * d * cp};
	float lift = follow ? 0.7f : 0.7f, h = land_height(want[0], want[2]) + lift;
	if (want[1] < h) want[1] = h;
	for (int i = 0; i < 3; i++) view[i] += (want[i] - view[i]) * (i == 1 ? 0.14f : 0.22f);
	push_out(view, 0.4f);
	h = land_height(view[0], view[2]) + 0.5f;
	if (view[1] < h) view[1] = h;
	float at[3] = {me.p[0] + s * 1.2f, me.p[1] + 1.45f, me.p[2] + c * 1.2f};
	camera_look(view, at, 1.45f, 0.3f, 420);
}

static void title_view(void) { // slowly past the colonnade and the lamp
	float a = now * 0.05f;
	float t = 0.5f + 0.5f * fsin(a - PI / 2);
	float i = t * (place.trail - 14);
	int k = i;
	const float *p = place.path[k], *q = place.path[k + 1];
	i -= k;
	float eye[3] = {flerp(p[0], q[0], i) - 7 - 4 * fsin(a * 2), flerp(p[1], q[1], i) + 6.5f, flerp(p[2], q[2], i) - 9};
	float h = land_height(eye[0], eye[2]) + 3;
	if (eye[1] < h) eye[1] = h;
	const float *n = place.path[k + 8 < place.trail ? k + 8 : place.trail - 1];
	static float at[3];
	if (!at[1]) at[0] = n[0], at[1] = n[1] + 1.5f, at[2] = n[2];
	at[0] += (n[0] + 1 - at[0]) * 0.01f, at[1] += (n[1] + 1.5f - at[1]) * 0.01f, at[2] += (n[2] - at[2]) * 0.01f;
	camera_look(eye, at, 1.45f, 0.3f, 420);
	memcpy(view, eye, 12);
}

// The title left alone plays itself: the demo walks the trail for the shards,
// saves nothing, and ends at a button. AUTOPLAY builds a disc that plays
// itself from the start and does save, for tests.
#ifdef AUTOPLAY
#define DEMO_WAIT 90
#define DEMO_SAVES 1
#define DEMO_LENGTH (1 << 30)
#else
#define DEMO_WAIT 1200
#define DEMO_SAVES 0
#define DEMO_LENGTH (100 * 60)
#endif
static int demo;
static void keep(void) {
	if (!demo || DEMO_SAVES) save_write(&save, sizeof save);
}
static void demo_step(void) {
	static int stuck, detour;
	const float *goal = place.lamp;
	float best = 1e9f;
	for (int i = 0; i < place.shards; i++) {
		float d = place.shard[i][2] - me.p[2];
		d = d < 0 ? 4 - d * 2 : d;
		if (!(save.shards >> i & 1) && d < best) best = d, goal = place.shard[i];
	}
	float x = goal[0], z = goal[2], high = goal == place.lamp ? 0 : goal[1] - 0.9f - land_height(x, z);
	static int climbing; // up the stairs, which rise along z, from their foot
	if (high < 0.8f) climbing = 0;
	else if (!climbing && (me.p[0] - x) * (me.p[0] - x) < 0.3f && me.p[2] < z - 5.5f && me.p[2] > z - 9) climbing = 1;
	else if (climbing && (me.p[2] > z + 1 || (me.p[0] - x) * (me.p[0] - x) > 2)) climbing = 0;
	if (high > 0.8f && !climbing) z -= 7.2f;
	if (!climbing && (z - me.p[2] > 7 || z - me.p[2] < -12)) { // along the trail
		float to = me.p[2] + (z > me.p[2] ? 5 : -5);
		int n = 0;
		while (n + 1 < place.trail && place.path[n + 1][2] < to) n++;
		x = place.path[n][0], z = place.path[n][2] + 2;
	}
	float dx = x - me.p[0], dz = z - me.p[2], d = 1 / fsqrt(dx * dx + dz * dz + 0.01f);
	dx *= d, dz *= d;
	if (me.speed < 1.2f) stuck++; else if (stuck) stuck--;
	if (stuck > 50) stuck = 0, detour = 40;
	if (detour) { // sideways round what is in the way
		detour--;
		float t = dx;
		dx = dx * 0.4f - dz, dz = dz * 0.4f + t;
	}
	float s = fsin(view_yaw), c = fcos(view_yaw);
	input.ly = -(dx * s + dz * c), input.lx = -(dx * c - dz * s);
	input.pressed = !climbing && (stuck == 25 || mode_time % 290 == 200) ? PAD_CROSS : 0;
}

static void start(int fresh) {
	if (fresh) {
		int best = save.best;
		memset(&save, 0, sizeof save);
		save.magic = 0x57494e44, save.version = 1, save.best = best;
		me_place(place.path[1][0], place.path[1][2]);
	} else {
		me_place(save.x, save.z);
	}
	me.yaw = view_yaw = 0.1f;
	view[0] = me.p[0] - 1, view[1] = me.p[1] + 5, view[2] = me.p[2] - 9;
	mode = PLAY, mode_time = 0;
	sound_music(2, 0.5f);
}

static int count_shards(void) {
	int n = 0;
	for (int i = 0; i < place.shards; i++) n += save.shards >> i & 1;
	return n;
}

static void play_step(void) {
	save.frames++;
	me_step(input.lx, input.ly, input.pressed & PAD_CROSS);
	for (int i = 0; i < place.shards; i++) {
		const float *s = place.shard[i];
		float dx = s[0] - me.p[0], dy = s[1] - me.p[1] - 0.9f, dz = s[2] - me.p[2];
		if (save.shards >> i & 1 || dx * dx + dy * dy + dz * dz > 1.5f) continue;
		save.shards |= 1 << i;
		sound_play(S_CHIME, 0.7f, 0, 1 + 0.06f * count_shards());
		for (int k = 0; k < 24; k++) mote(s[0], s[1], s[2], frand() * 5 - 2.5f, frand() * 4 - 1, frand() * 5 - 2.5f, 0.9f + 0.4f * frand(), 0.22f, rgba(128, 100, 50, 110), 1);
		save.x = me.p[0], save.z = me.p[2];
		keep();
	}
	float dx = me.p[0] - place.lamp[0], dz = me.p[2] - place.lamp[2];
	if (count_shards() == place.shards && dx * dx + dz * dz < 64) {
		mode = DONE, mode_time = 0;
		save.lit = 1;
		if (!save.best || save.frames < save.best) save.best = save.frames;
		save.x = me.p[0], save.z = me.p[2];
		keep();
		sound_music(3, 0.6f);
		for (int k = 0; k < 6; k++) sound_play(S_CHIME, 0.35f, k * 0.3f - 0.75f, 0.5f + 0.25f * k);
	}
}

static const char *clock_text(int frames) {
	static char s[16];
	int c = frames * 100 / 60;
	sprintf(s, "%d:%02d.%02d", c / 6000, c / 100 % 60, c % 100);
	return s;
}

static int fps_shown;
static void draw_hud(void) {
	char s[64];
	hud_begin();
	const u32 cream = rgba(250, 238, 214, 124), orange = rgba(255, 170, 80, 124);
	if (mode == TITLE) {
		rect(0, 0, video.width, 448, rgba(10, 14, 30, 34), BLEND_MIX);
		text_mid(118, 2.2f, cream, "WINDWARD LIGHT");
		text_mid(172, 0.8f, orange, "CARRY THE TEN SHARDS TO THE DARK LIGHTHOUSE");
		if (mode_time % 80 < 56) text_mid(300, 1.1f, cream, loaded.magic && !loaded.lit ? "START: CONTINUE" : "PRESS START");
		if (loaded.magic && !loaded.lit) text_mid(330, 0.8f, cream, "TRIANGLE: NEW WALK");
		text_mid(396, 0.65f, rgba(230, 226, 220, 90), "LEFT STICK: RUN   X: JUMP   RIGHT STICK: LOOK");
		if (save.best) sprintf(s, "BEST %s", clock_text(save.best)), text_mid(424, 0.65f, rgba(230, 226, 220, 90), s);
	} else {
		int n = count_shards();
		sprite(&tx_glow, 18, 14, 50, 46, 0, 0, 64, 64, rgba(128, 96, 48, 128), BLEND_ADD);
		sprintf(s, "%d/%d", n, place.shards);
		text(50, 20, 1, cream, s);
		text(video.width - 24 - text_width(0.8f, clock_text(save.frames)), 22, 0.8f, cream, clock_text(save.frames));
		if (mode == PLAY) {
			if (mode_time < 420 && !count_shards() && !demo) text_mid(380, 0.75f, rgba(250, 238, 214, 110), "FOLLOW THE TRAIL. SHARDS GLOW GOLD.");
			float dx = me.p[0] - place.lamp[0], dz = me.p[2] - place.lamp[2];
			if (dx * dx + dz * dz < 100 && n < place.shards) sprintf(s, "THE LAMP NEEDS %d MORE", place.shards - n), text_mid(380, 0.9f, cream, s);
		} else {
			text_mid(110, 1.8f, cream, "THE LAMP IS LIT");
			sprintf(s, "TIME %s", clock_text(save.frames));
			text_mid(160, 1, orange, s);
			sprintf(s, "BEST %s", clock_text(save.best));
			text_mid(188, 1, cream, s);
			if (mode_time > 240 && mode_time % 80 < 56) text_mid(380, 0.9f, cream, "START: WALK AGAIN");
		}
		if (demo && !DEMO_SAVES && mode_time % 80 < 56) text_mid(410, 0.9f, cream, "DEMO: PRESS START");
		if (save_state == SAVE_BUSY) text(24, 416, 0.7f, orange, "SAVING");
	}
	if (stats) {
		sprintf(s, "%d TRIS  %d FPS", tris_drawn, fps_shown);
		text(24, 54, 0.6f, rgba(200, 255, 200, 110), s);
	}
}

int main(void) {
	static const Video v = {.width = 512, .height = 448, .psm = PSMCT32, .zpsm = PSMZ24};
	boot();
	video_init(&v);
	pak_load("CAPE.PAK");
	font = texture("font.tex", 0);
	hud_begin();
	text_mid(210, 0.9f, rgba(230, 220, 200, 110), "LOADING");
	frame_end();
	world_load();
	for (int i = 0; i < M_COUNT; i++) part[i] = pak_file(part_names[i]);
	shard_mesh = pak_file("shard.msh");
	input_init();
	save_init("BAPS-00001WINDWARD", "WindwardLight");
	save_read(&loaded, sizeof loaded);
	sound_init("sound.bnk");
	sound_loop(0, S_WIND, 0.18f, 1);
	sound_loop(1, S_SEA, 0.16f, 1);
	sound_music(1, 0.5f);
	me_place(place.path[1][0], place.path[1][2]);
	world_lights();
	int checked = 0;
	u32 mark = vblanks;
	for (;;) {
		now += dt;
		if (now > 2000 * PI) now -= 2000 * PI;
		mode_time++;
		input_read();
		if (!checked && save_state != SAVE_BUSY) {
			checked = 1;
			if (save_state == SAVE_OK && loaded.magic == save.magic && loaded.version == 1) save = loaded; else memset(&loaded, 0, sizeof loaded);
		}
		if (input.pressed & PAD_SELECT) stats ^= 1;
		static Save mine;
		if (demo && ((!DEMO_SAVES && input.pressed) || mode_time > DEMO_LENGTH || (mode == DONE && mode_time > 900))) { // back to the title, the player's own walk kept
			demo = 0, save = mine, mode = TITLE, mode_time = 0, input.pressed = 0;
			me_place(place.path[1][0], place.path[1][2]);
			sound_music(1, 0.5f);
		}
		if (demo && mode == PLAY) demo_step();
		if (mode == DONE && !input.rx) view_yaw += 0.005f, view_pitch += (0.12f - view_pitch) * 0.01f; // once round the lamp
		if (mode == TITLE && mode_time > DEMO_WAIT) mine = save, start(1), demo = 1;
		if (mode == TITLE && mode_time > 30) {
			if (input.pressed & PAD_START) start(!loaded.magic || save.lit);
			else if (input.pressed & PAD_TRIANGLE) start(1);
		} else if (mode == DONE && mode_time > 240 && (input.pressed & PAD_START)) {
			start(1);
		} else if (mode == PLAY) {
			play_step();
		} else if (mode == DONE) {
			me_step(input.lx, input.ly, input.pressed & PAD_CROSS);
		}
		if (mode == TITLE) title_view(); else view_step(1);
		mat4 torso, hips;
		body_pose(torso, hips);
		cloth_step(torso);
		motes_step();
		float g = gust(view[0], view[2]), sea = fclamp(1.2f - view[1] / 34, 0.25f, 1);
		if (frame_no % 4 == 0) {
			sound_loop(0, S_WIND, 0.10f + 0.10f * g, 0.8f + 0.25f * g);
			sound_loop(1, S_SEA, 0.22f * sea, 1);
		}
		sound_flush();

		dl_reg(FOG_R | FOG_G << 8 | FOG_B << 16, GS_FOGCOL);
		dl_clear(FOG_R, FOG_G, FOG_B);
		camera_consts(40, 330);
		world_sky();
		camera_consts(40, 330);
		world_land(240);
		if (mode != TITLE) {
			world_shadow(me.p[0], me.p[1], me.p[2], 0.55f, fclamp(0.75f - (me.p[1] - ground_at(me.p[0], me.p[2], me.p[1])) * 0.2f, 0, 1));
			draw_me(torso, hips);
		}
		world_sea(now);
		draw_gulls();
		world_foam(now);
		world_tufts(45);
		draw_shards();
		if (mode == DONE || mode == TITLE) draw_lamp(mode == DONE ? fclamp(mode_time / 120.0f, 0, 1) : 0.55f);
		motes_draw();
		draw_hud();
		frame_end();
		if (frame_no % 60 == 0) {
			u32 v_ = vblanks;
			fps_shown = 3600 / (int)(v_ - mark ? v_ - mark : 1);
			mark = v_;
		}
	}
}
