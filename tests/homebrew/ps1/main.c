// Windward Light: carry ten shards along a windy cliff to a dark lighthouse.
// The PS1 telling of the PS2 homebrew game in ../game: the same traveller,
// scarf, coast and light, drawn and played from scratch for this machine.
#include "ps1.h"
#include "assets.h"

extern const u8 assets[];
#define ASSET(t, name) ((const t *)(assets + A_##name))
#define M 128 // units in a metre
#define NEAR 150
#define H 256
#define OT 2048

typedef struct { s16 x, y, z, pad; u32 lit, flat; } Vert; // colour under a texture, and without one
typedef struct { u16 v[4]; u8 tex, flag; u16 pad; } Quad;
typedef struct { s16 x, y, z, r; u16 v, nv, q, nq; } Prop;
typedef struct { s16 x, z, r, pad; } Block;
typedef struct { s16 x, y, z, pad; } Point;
typedef struct { u32 xy; s32 z; u32 fog, lit; } Seen; // a vertex on the screen
typedef struct { s16 m[3][3]; } Mat;

static const Vert *ground;
static const u8 *cells;
static const Prop *props;
static const Block *blocks;
static const Point *shards;

// ----------------------------------------------------------------- maths

static int isin(int a) { return ASSET(s16, SIN)[a >> 2 & 1023]; }
static int icos(int a) { return isin(a + 1024); }
static int iabs(int a) { return a < 0 ? -a : a; }
static int clamp(int v, int lo, int hi) { return v < lo ? lo : v > hi ? hi : v; }
static u32 isqrt(u32 v) {
	u32 r = 0, b = 1u << 30;
	while (b > v) b >>= 2;
	for (; b; b >>= 2)
		if (v >= r + b) v -= r + b, r = (r >> 1) + b;
		else r >>= 1;
	return r;
}
static int iatan(int y, int x) { // 4096 to the turn, from +x towards +y
	int ax = iabs(x), ay = iabs(y), a;
	if (!ax && !ay) return 0;
	int t = ax > ay ? (ay << 10) / ax : (ax << 10) / ay;
	a = (t * (652 + (142 * (1024 - t) >> 10))) >> 10; // to 1/8 of a turn
	a = a * 512 / 652;
	if (ay > ax) a = 1024 - a;
	if (x < 0) a = 2048 - a;
	return y < 0 ? -a : a;
}
static u32 seed = 1;
static int rnd(int n) { return (int)((seed = seed * 1103515245 + 12345) >> 16) % n; }
static void mul(Mat *o, const Mat *a, const Mat *b) {
	Mat t;
	for (int i = 0; i < 3; i++)
		for (int j = 0; j < 3; j++) t.m[i][j] = (a->m[i][0] * b->m[0][j] + a->m[i][1] * b->m[1][j] + a->m[i][2] * b->m[2][j]) >> 12;
	*o = t;
}

// ---------------------------------------------------------------- drawing

static u32 ot[2][OT], packets[2][24000];
static u32 *next, *table;
static int buffer, prims;
static volatile int vblanks;
static Mat view;
static s32 eye[3];
static Seen seen[2][COLS], *row[2];
static Seen pool[256];

static void on_vblank(void) { vblanks++; }

static void link(u32 *p, int words, int z) {
	z = clamp(z, 0, OT - 1);
	*p = words << 24 | (table[z] & 0xffffff);
	table[z] = (u32)p & 0xffffff;
	next = p + words + 1;
	prims++;
}
static int room(void) { return next < packets[buffer] + 23900; }

static void gpu_wait(void) {
	while (DMA(2, 2) & 1 << 24) {}
	while (!(GP1 & 1 << 26)) {}
}

static void gte_load(const Mat *r, s32 x, s32 y, s32 z) { // at (x, y, z) in the world
	const s16(*m)[3] = r->m;
	ctc2(0, (u16)m[0][0] | m[0][1] << 16);
	ctc2(1, (u16)m[0][2] | m[1][0] << 16);
	ctc2(2, (u16)m[1][1] | m[1][2] << 16);
	ctc2(3, (u16)m[2][0] | m[2][1] << 16);
	ctc2(4, (s32)m[2][2]);
	const s16(*v)[3] = view.m;
	x -= eye[0], y -= eye[1], z -= eye[2];
	ctc2(5, (v[0][0] * x + v[0][1] * y + v[0][2] * z) >> 12);
	ctc2(6, (v[1][0] * x + v[1][1] * y + v[1][2] * z) >> 12);
	ctc2(7, (v[2][0] * x + v[2][1] * y + v[2][2] * z) >> 12);
}

// Fog begins at 26 m and is whole at 100 m: IR0 = DQA * H/z + DQB.
#define FOG0 3300
#define FOG1 12800
static u32 haze = 0x9cd0f0; // bbggrr of the horizon
static void fog(int less) { // less: of 4096, how far it stays from whole
	int q0 = (H << 16) / FOG0, q1 = (H << 16) / FOG1, dqa = -(1 << 24) / (q0 - q1);
	ctc2(27, dqa);
	ctc2(28, -dqa * q0 - (less << 12));
}
static void gte_init(void) {
	__asm__ volatile("mfc0 $8, $12\n\tnop\n\tlui $9, 0x4000\n\tor $8, $8, $9\n\tmtc0 $8, $12\n\tnop\n\tnop" : : : "$8", "$9");
	ctc2(24, 160 << 16);
	ctc2(25, 120 << 16);
	ctc2(26, H);
	fog(0);
}

static inline void project(Seen *o, const Vert *v) {
	__asm__ volatile("lwc2 $0, 0(%0)\n\tlwc2 $1, 4(%0)\n\tlwc2 $6, 12(%0)" : : "r"(v));
	gte(RTPS);
	__asm__ volatile("nop\n\tswc2 $14, 0(%0)\n\tswc2 $19, 4(%0)" : : "r"(o) : "memory");
	gte(DPCS);
	__asm__ volatile("nop\n\tswc2 $22, 8(%0)" : : "r"(o) : "memory");
	o->lit = v->lit;
}

static inline int uv(int tex, int k, int flip) {
	int u = k & 1 ? 63 : 0, v = k & 2 ? 63 : 0;
	if (flip & 1) u = 63 - u;
	if (flip & 2) v = 63 - v;
	return (tex & 3) * 64 + u | ((tex >> 2) * 64 + v) << 8;
}
#define PAGE (5 | 2 << 7) // the textures at (320, 0), 15-bit

static u32 uvs(int tex, const u8 *at, int k) { return uv(tex, 0, 0) + (at[k * 2] | at[k * 2 + 1] << 8); }

// flag: 1, 2 mirror the texture; 4 seen from both sides; 8 no texture needed.
static void quad(const Seen *a, const Seen *b, const Seen *c, const Seen *d, int tex, int flag, const u8 *at, int bias) {
	int lo = a->z, hi = a->z;
	if (b->z < lo) lo = b->z;
	if (c->z < lo) lo = c->z;
	if (d->z < lo) lo = d->z;
	if (b->z > hi) hi = b->z;
	if (c->z > hi) hi = c->z;
	if (d->z > hi) hi = d->z;
	if (lo < NEAR || !room()) return;
	const Seen *s[4] = {a, b, c, d};
	int out = 15;
	for (int i = 0; i < 4; i++) {
		int x = (s16)s[i]->xy, y = (s32)s[i]->xy >> 16;
		out &= (x < 0) | (x > 319) << 1 | (y < 0) << 2 | (y > 239) << 3;
	}
	if (out) return;
	if (!(flag & 4)) {
		mtc2(12, a->xy);
		mtc2(13, b->xy);
		mtc2(14, c->xy);
		gte(NCLIP);
		int n = mfc2(24);
		if (n <= 0) {
			mtc2(12, b->xy);
			mtc2(13, d->xy);
			mtc2(14, c->xy);
			gte(NCLIP);
			if (mfc2(24) <= 0) return;
		}
	}
	int z = ((a->z + b->z + c->z + d->z) >> 5) + bias;
	u32 *p = next;
	if (tex == T_NONE || (lo > FOG0 && tex != T_TUFT)) {
		p[1] = 0x38000000 | (a->fog & 0xffffff), p[2] = a->xy;
		p[3] = b->fog, p[4] = b->xy;
		p[5] = c->fog, p[6] = c->xy;
		p[7] = d->fog, p[8] = d->xy;
		link(p, 8, z);
	} else {
		if (tex == T_TUFT && lo > FOG0 * 2) return;
		p[1] = 0x3c000000 | (a->lit & 0xffffff), p[2] = a->xy;
		p[4] = b->lit, p[5] = b->xy;
		p[7] = c->lit, p[8] = c->xy;
		p[10] = d->lit, p[11] = d->xy;
		if (at) p[3] = uvs(tex, at, 0), p[6] = uvs(tex, at, 1) | PAGE << 16, p[9] = uvs(tex, at, 2), p[12] = uvs(tex, at, 3);
		else p[3] = uv(tex, 0, flag), p[6] = uv(tex, 1, flag) | PAGE << 16, p[9] = uv(tex, 2, flag), p[12] = uv(tex, 3, flag);
		link(p, 12, z);
	}
}

static void model(const Vert *v, int nv, const Quad *q, int nq) {
	for (int i = 0; i < nv; i++) project(&pool[i], &v[i]);
	for (int i = 0; i < nq; i++, q++) quad(&pool[q->v[0]], &pool[q->v[1]], &pool[q->v[2]], &pool[q->v[3]], q->tex & 0x80 && q->tex != T_NONE ? q->tex & 15 : q->tex, q->tex & 0x80 && q->tex != T_NONE ? 4 : 0, 0, 0);
}
#define MODEL(n) model(ASSET(Vert, V_##n), N_V_##n, ASSET(Quad, Q_##n), N_Q_##n)

static u32 mid(u32 a, u32 b) { return ((a ^ b) & 0xfefefe) / 2 + (a & b); }
static void half(Vert *o, const Vert *a, const Vert *b) {
	o->x = (a->x + b->x) >> 1, o->y = (a->y + b->y) >> 1, o->z = (a->z + b->z) >> 1;
	o->lit = mid(a->lit, b->lit), o->flat = mid(a->flat, b->flat);
}

// A cell of the ground near the eye, in 4 or 16 pieces: the GPU bends
// textures on a slope, and draws nothing of a quad that reaches the eye.
// The whole cell goes under them: it shows where a piece's corner leaves a
// crack beside a cell in one piece.
static void near_cell(const Vert *a, const Vert *b, const Vert *c, const Vert *d, int tex, int flip, int u, int v, int size) {
	Vert g[9];
	Seen s[9];
	g[0] = *a, g[2] = *b, g[6] = *c, g[8] = *d;
	half(&g[1], a, b), half(&g[3], a, c), half(&g[5], b, d), half(&g[7], c, d), half(&g[4], &g[3], &g[5]);
	for (int i = 0; i < 9; i++) project(&s[i], &g[i]);
	size >>= 1;
	for (int k = 0; k < 4; k++) {
		int i = (k & 1) + (k >> 1) * 3, u0 = u + (k & 1) * size, v0 = v + (k >> 1) * size;
		int z0 = s[i].z, z1 = s[i + 1].z, z2 = s[i + 3].z, z3 = s[i + 4].z, lo = z0, hi = z0;
		if (z1 < lo) lo = z1; if (z2 < lo) lo = z2; if (z3 < lo) lo = z3;
		if (z1 > hi) hi = z1; if (z2 > hi) hi = z2; if (z3 > hi) hi = z3;
		if (hi < NEAR) continue;
		if (lo < 170 && size > 16) {
			near_cell(&g[i], &g[i + 1], &g[i + 3], &g[i + 4], tex, flip, u0, v0, size);
			continue;
		}
		u8 at[8];
		for (int n = 0; n < 4; n++) {
			int uu = u0 + (n & 1) * size, vv = v0 + (n >> 1) * size;
			uu -= uu > 63, vv -= vv > 63;
			at[n * 2] = flip & 1 ? 63 - uu : uu, at[n * 2 + 1] = flip & 2 ? 63 - vv : vv;
		}
		quad(&s[i], &s[i + 1], &s[i + 3], &s[i + 4], tex, 0, at, 24);
	}
}

static void draw_ground(void) {
	gte_load(&view, 0, 0, 0);
	int r0 = clamp(eye[2] / STEP - 1, 0, ROWS - 2), r1 = clamp(r0 + 32, 0, ROWS - 1), dir = view.m[2][2];
	if (dir < 0) r1 = clamp(eye[2] / STEP + 2, 1, ROWS - 1), r0 = clamp(r1 - 34, 0, ROWS - 1);
	else if (dir < 1500) r0 = clamp(r0 - 14, 0, ROWS - 2);
	row[0] = seen[0], row[1] = seen[1];
	const Vert *v = ground + r0 * COLS;
	for (int j = 0; j < COLS; j++) project(&row[0][j], &v[j]);
	for (int i = r0; i < r1; i++, v += COLS) {
		for (int j = 0; j < COLS; j++) project(&row[1][j], &v[COLS + j]);
		for (int j = 0; j < COLS - 1; j++) {
			// Far edge first, so that it is drawn as it is seen from above.
			Seen *a = &row[1][j], *b = &row[1][j + 1], *c = &row[0][j], *d = &row[0][j + 1];
			int tex = cells[i * (COLS - 1) + j], flip = (i * 5 + j * 3) & 3;
			int lo = a->z, hi = a->z;
			if (b->z < lo) lo = b->z; if (c->z < lo) lo = c->z; if (d->z < lo) lo = d->z;
			if (b->z > hi) hi = b->z; if (c->z > hi) hi = c->z; if (d->z > hi) hi = d->z;
			if (hi < NEAR) continue;
			if (lo < 760) quad(a, b, c, d, tex, flip, 0, 60), near_cell(&v[COLS + j], &v[COLS + j + 1], &v[j], &v[j + 1], tex, flip, 0, 0, 64);
			else quad(a, b, c, d, tex, flip, 0, 24);
		}
		Seen *t = row[0];
		row[0] = row[1], row[1] = t;
	}
}

static int now; // in vblanks

static void draw_sea(void) {
	enum { CELL = 1536, W = 11, L = 14 };
	static Seen sea[2][W + 1];
	int x0 = 700, z0 = eye[2] / CELL * CELL - CELL * 2;
	if (view.m[2][2] < 0) z0 = eye[2] / CELL * CELL - CELL * (L - 2);
	Vert v = {.y = SEA_Y};
	gte_load(&view, 0, 0, 0);
	for (int i = 0; i <= L; i++) {
		for (int j = 0; j <= W; j++) {
			int k = j < 4 ? j * CELL : (4 + (j - 4) * 2) * CELL, z = z0 + i * CELL;
			v.x = clamp(x0 + k, 0, 32000), v.z = clamp(z, -32000, 32000);
			int w = isin(now * 14 + v.x * 3 + v.z * 2) + isin(now * 9 - v.x + v.z * 5) + 8192 >> 9; // 0..32
			v.lit = (118 + w) | (122 + w) << 8 | (126 + w) << 16;
			v.flat = (76 + w) | (104 + w) << 8 | (122 + w) << 16;
			Seen *o = &sea[i & 1][j];
			project(o, &v);
			o->fog = mid(o->fog, v.flat); // it shows further than the land
		}
		if (i)
			for (int j = 0; j < W; j++) {
				Seen *a = &sea[i & 1][j], *c = &sea[~i & 1][j];
				quad(a, a + 1, c, c + 1, T_SEA, (now >> 5 & 1) | (i + j & 1) << 1, 0, 300);
			}
	}
}

static void draw_props(void) {
	const Vert *v = ASSET(Vert, PROP_VERTS);
	const Quad *q = ASSET(Quad, PROP_QUADS);
	gte_load(&view, 0, 0, 0);
	for (int i = 0; i < N_PROPS; i++) {
		const Prop *p = &props[i];
		int dx = p->x - eye[0], dy = p->y - eye[1], dz = p->z - eye[2];
		int z = (view.m[2][0] * dx + view.m[2][1] * dy + view.m[2][2] * dz) >> 12;
		int landmark = i >= N_PROPS - 2; // the lighthouse, seen from anywhere
		if (z < -p->r || (z > 10500 + p->r && !landmark)) continue;
		int x = (view.m[0][0] * dx + view.m[0][2] * dz) >> 12;
		if (iabs(x) - p->r * 3 / 2 > z * 5 / 8) continue;
		if (z > FOG0 * 2 && q[p->q].tex & 0x80) continue; // grass too far to be drawn
		if (landmark) fog(1300);
		model(v + p->v, p->nv, q + p->q, p->nq);
	}
	fog(0);
}

// A rectangle or a letter, over everything (z 0) or under it.
static void sprite(int x, int y, int w, int h, int tex, int u, int v, u32 col, int z) {
	u32 *p = next;
	if (!room()) return;
	p[1] = 0xe1000400 | PAGE;
	link(p, 1, z);
	p = next;
	p[1] = 0x64000000 | col, p[2] = (x & 0xffff) | y << 16;
	p[3] = (tex & 3) * 64 + u | ((tex >> 2) * 64 + v) << 8, p[4] = w | h << 16;
	link(p, 4, z);
}
static int text(int x, int y, const char *s, u32 col) {
	for (; *s; s++, x += 6) {
		int k = *s - 32;
		if (k > 0) sprite(x + 1, y + 1, 5, 7, T_FONT, k % 10 * 6, k / 10 * 8, 0, 0), sprite(x, y, 5, 7, T_FONT, k % 10 * 6, k / 10 * 8, col, 0);
	}
	return x;
}
static int length(const char *s) { int n = 0; while (s[n]) n++; return n; }
static void centred(int y, const char *s, u32 col) { text(160 - length(s) * 3, y, s, col); }
static char *digits(char *o, int v, int n) {
	for (int i = n - 1; i >= 0; i--, v /= 10) o[i] = '0' + v % 10;
	return o + n;
}

static void band(int y0, int y1, u32 c0, u32 c1) {
	if (y1 <= 0 || y0 >= 240 || y1 <= y0) return;
	u32 *p = next;
	p[1] = 0x38000000 | c0, p[2] = y0 << 16;
	p[3] = c0, p[4] = 320 | y0 << 16;
	p[5] = c1, p[6] = y1 << 16;
	p[7] = c1, p[8] = 320 | y1 << 16;
	link(p, 8, OT - 1);
}
static void add_glow(int x, int y, int r, u32 col, int z) { // added to what is there
	if (x < -r || x > 320 + r || y < -r || y > 240 + r || !room()) return;
	u32 *p = next, page = (PAGE | 1 << 5) << 16;
	p[1] = 0x2e000000 | col, p[2] = (x - r & 0xffff) | (y - r) << 16, p[3] = uv(T_GLOW, 0, 0);
	p[4] = (x + r & 0xffff) | (y - r) << 16, p[5] = uv(T_GLOW, 1, 0) | page;
	p[6] = (x - r & 0xffff) | (y + r) << 16, p[7] = uv(T_GLOW, 2, 0);
	p[8] = (x + r & 0xffff) | (y + r) << 16, p[9] = uv(T_GLOW, 3, 0);
	link(p, 9, z);
}
static int see(int x, int y, int z, int *sx, int *sy) { // a point's place on the screen, its depth
	gte_load(&view, x, y, z);
	mtc2(0, 0);
	mtc2(1, 0);
	gte(RTPS);
	int xy = mfc2(14);
	*sx = (s16)xy, *sy = xy >> 16;
	return mfc2(19);
}

static int cam_yaw, cam_pitch = 110;

static void draw_sky(void) {
	int y = 120 - (isin(cam_pitch) * H) / icos(cam_pitch);
	int sx, sy;
	// Things in a table entry are drawn last in, first out: the sun, then the sky.
	int a = cam_yaw - 440;
	if (icos(a) > 1500) {
		sx = 160 - isin(a) * H / icos(a), sy = y - 46;
		add_glow(sx, sy, 90, 0x4a70a0, OT - 1);
		add_glow(sx, sy, 26, 0xc0e0ff, OT - 1);
	}
	band(y, 240, haze, 0x6c6040);
	band(y - 42, y, 0x90b8e0, haze);
	band(y - 110, y - 42, 0xa08c80, 0x90b8e0);
	band(-240 + y, y - 110, 0x7c5c48, 0xa08c80);
	(void)sy;
}

// ------------------------------------------------------------------ sound

enum { V_BELL = 0, V_STEP = 6, V_WIND = 8, V_GUST = 9 };
static int voice_at;
static u32 where[3]; // samples in sound RAM, in bytes

static void spu_wait(int on) { while ((SPU(0x1ae) & 0x3f) != (on & 0x3f)) {} }
static void spu_upload(u32 at, const u8 *data, int bytes) {
	SPU(0x1ac) = 4;
	SPU(0x1a6) = at >> 3;
	for (int i = 0; i < bytes; i += 64) {
		for (int k = 0; k < 64 && i + k < bytes; k += 2) SPU(0x1a8) = data[i + k] | data[i + k + 1] << 8;
		SPU(0x1aa) = 0xc010;
		spu_wait(0x10);
		while (SPU(0x1ae) & 1 << 10) {}
		SPU(0x1aa) = 0xc000;
		spu_wait(0);
	}
}
static void play(int v, int sample, int pitch, int l, int r, u32 adsr) {
	SPU(v * 16 + 0) = l, SPU(v * 16 + 2) = r;
	SPU(v * 16 + 4) = pitch, SPU(v * 16 + 6) = where[sample] >> 3;
	SPU(v * 16 + 8) = adsr & 0xffff, SPU(v * 16 + 10) = adsr >> 16;
	if (v < 16) SPU(0x188) = 1 << v;
	else SPU(0x18a) = 1 << (v - 16);
}
static void bell(int semis, int vol) {
	static const u16 up[12] = {4096, 4340, 4598, 4871, 5161, 5468, 5793, 6137, 6502, 6889, 7298, 7732};
	int p = up[semis % 12] >> 1 << semis / 12;
	play(V_BELL + voice_at++ % 6, 0, p, vol, vol, 0x5fc080ff);
}
static void sound_init(void) {
	SPU(0x180) = SPU(0x182) = 0;
	SPU(0x1aa) = 0;
	SPU(0x18c) = 0xffff, SPU(0x18e) = 0xff;
	SPU(0x190) = SPU(0x192) = SPU(0x194) = SPU(0x196) = SPU(0x198) = SPU(0x19a) = 0;
	SPU(0x184) = SPU(0x186) = 0;
	SPU(0x1aa) = 0xc000;
	spu_wait(0);
	u32 at = 0x1010;
	static const int src[3][2] = {{A_S_BELL, N_S_BELL}, {A_S_STEP, N_S_STEP}, {A_S_WIND, N_S_WIND}};
	for (int i = 0; i < 3; i++) {
		where[i] = at;
		spu_upload(at, assets + src[i][0], src[i][1]);
		at += (src[i][1] + 15) & ~15;
	}
	SPU(0x180) = SPU(0x182) = 0x3fff;
	SPU(0x1b0) = SPU(0x1b2) = 0x5800; // the disc's level
	SPU(0x1aa) = 0xc001;
	spu_wait(1);
	play(V_WIND, 2, 0x700, 0, 0, 0x5fc0c0ff);
	play(V_GUST, 2, 0xb00, 0, 0, 0x5fc0c0ff);
}

// ------------------------------------------------------------------ music
// Two songs share the file: channel 0 plays, channel 1 once the light burns.
// The drive plays it by itself; a clock says when to begin again.

static volatile const u32 music_at[2] = {0x4953554d, 0}; // "MUSI", and the sector build.sh writes here
static int music_left = -1, song;

static int cd_ack(void) { // the drive's answer, 0 when none comes
	R8(0x1f801800) = 1;
	for (int i = 0; i < 400000; i++) {
		int f = R8(0x1f801803) & 7;
		if (!f) continue;
		R8(0x1f801803) = 0x5f;
		R8(0x1f801800) = 0;
		while (R8(0x1f801800) & 0x20) (void)R8(0x1f801801);
		R8(0x1f801800) = 1;
		return f;
	}
	return 0;
}
static int cd(int cmd, int n, int a, int b, int c) {
	int p[3] = {a, b, c};
	R8(0x1f801800) = 1;
	R8(0x1f801803) = 0x5f;
	R8(0x1f801800) = 0;
	while (R8(0x1f801800) & 0x80) {}
	for (int i = 0; i < n; i++) R8(0x1f801802) = p[i];
	R8(0x1f801801) = cmd;
	return cd_ack();
}
static int bcd(int v) { return v / 10 << 4 | v % 10; }
static void music_start(int which) {
	if (!music_at[1]) return;
	int lba = music_at[1] + 150;
	song = which;
	music_left = -1;
	if (!cd(0x0a, 0, 0, 0, 0) || cd_ack() != 2) return; // Init: no drive, no music
	cd(0x0c, 0, 0, 0, 0); // Demute
	cd(0x0d, 2, 1, which, 0); // Setfilter: file 1, channel
	cd(0x0e, 1, 0x48, 0, 0); // Setmode: XA sound, filtered, single speed
	R8(0x1f801800) = 2, R8(0x1f801802) = 0x80;
	R8(0x1f801800) = 3, R8(0x1f801801) = 0x80, R8(0x1f801802) = 0, R8(0x1f801803) = 0x20;
	R8(0x1f801800) = 2, R8(0x1f801803) = 0;
	cd(0x02, 3, bcd(lba / 4500), bcd(lba / 75 % 60), bcd(lba % 75));
	cd(0x1b, 0, 0, 0, 0); // ReadS
	music_left = MUSIC_SECTORS * 60 / 75 - 30;
}
static void music_loop(int ticks) {
	if (music_left < 0 || (music_left -= ticks) > 0) return;
	int lba = music_at[1] + 150;
	cd(0x02, 3, bcd(lba / 4500), bcd(lba / 75 % 60), bcd(lba % 75));
	cd(0x1b, 0, 0, 0, 0);
	music_left = MUSIC_SECTORS * 60 / 75;
}

// -------------------------------------------------------------------- pad
// Read from the port itself: sticks and motors need the pad's own commands.

static struct { int there, sticks, held, was, lx, ly, rx, ry, big; } pad;

static int pad_talk(const u8 *send, u8 *got, int n) { // bytes answered
	int i;
	R16(0x1f80104a) = 0;
	R16(0x1f801048) = 0x0d, R16(0x1f80104e) = 0x88;
	R16(0x1f80104a) = 0x1003;
	for (volatile int k = 0; k < 60; k++) {}
	for (i = 0; i < n; i++) {
		R16(0x1f80104a) = 0x1013;
		I_STAT = ~(1u << 7);
		R8(0x1f801040) = send[i];
		int t = 4000;
		while (!(R16(0x1f801044) & 2) && --t) {}
		if (!t) break;
		got[i] = R8(0x1f801040);
		if (i == 2 && !((got[1] & 15) * 2 + 3 >= n)) n = (got[1] & 15) * 2 + 3;
		if (i + 1 == n) { i++; break; }
		for (t = 400; !(I_STAT & 1 << 7) && --t;) {}
		if (!t) { i++; break; }
	}
	R16(0x1f80104a) = 0;
	return i;
}
static void pad_read(void) {
	static const u8 on[4][9] = {{1, 0x43, 0, 1}, {1, 0x44, 0, 1, 3}, {1, 0x4d, 0, 0, 1, 255, 255, 255, 255}, {1, 0x43, 0, 0}};
	static int tried;
	u8 send[9] = {1, 0x42, 0, 0, pad.big}, got[9];
	pad.was = pad.held;
	int n = pad_talk(send, got, 9);
	if (n < 5 || got[2] != 0x5a) {
		pad.there = pad.held = tried = 0;
		pad.lx = pad.ly = pad.rx = pad.ry = 0;
		return;
	}
	pad.held = ~(got[3] | got[4] << 8) & 0xffff;
	pad.sticks = got[1] == 0x73 && n >= 9;
	int *to[4] = {&pad.rx, &pad.ry, &pad.lx, &pad.ly};
	for (int i = 0; i < 4; i++) {
		int v = pad.sticks ? got[5 + i] - 128 : 0;
		*to[i] = iabs(v) < 24 ? 0 : v;
	}
	if (!pad.there++) return;
	if (!pad.sticks && tried < 3) {
		tried++;
		for (int i = 0; i < 4; i++) pad_talk(on[i], got, 9);
	}
}
enum { SELECT = 1, START = 8, UP = 16, RIGHT = 32, DOWN = 64, LEFT = 128, L2 = 256, R2 = 512, L1 = 1024, R1 = 2048, TRIANGLE = 4096, CIRCLE = 8192, CROSS = 16384, SQUARE = 32768 };
static int hit(int b) { return pad.held & ~pad.was & b; }

// ------------------------------------------------------------------- world

static int floor_at(int x, int z) { // the ground's y
	int r = clamp(z / STEP, 0, ROWS - 2), f = clamp(z - r * STEP, 0, STEP), y[2];
	for (int k = 0; k < 2; k++) {
		const Vert *v = ground + (r + k) * COLS;
		int j = 0;
		while (j < COLS - 2 && v[j + 1].x < x) j++;
		y[k] = v[j].y + (v[j + 1].y - v[j].y) * clamp(x - v[j].x, 0, v[j + 1].x - v[j].x) / (v[j + 1].x - v[j].x);
	}
	return y[0] + (y[1] - y[0]) * f / STEP;
}
static int edge_at(int z) {
	int r = clamp(z / STEP, 0, ROWS - 2), f = clamp(z - r * STEP, 0, STEP);
	int a = ground[r * COLS + 11].x, b = ground[(r + 1) * COLS + 11].x;
	return a + (b - a) * f / STEP;
}

// The traveller. Positions in 1/16 units, speeds a vblank.
static struct { s32 x, y, z, vy, vx, vz; int yaw, speed, phase, air, land, safe[3]; } me;
static int got, count, lit, frames_played, best, message;
static enum { TITLE, PLAY, DONE } mode;

typedef struct { s32 p[3], q[3]; } Node;
enum { CC = 5, CR = 6, SC = 8 };
static Node cape[CR][CC], scarf[SC][2];
static Mat body;

static int gust(void) { return 4096 + (isin(now * 9 + (me.z >> 9)) >> 1) + (isin(now * 23 + 700) >> 2); } // about 1024..7168

static void anchor(int x, int y, int z, s32 *o) { // a point of the body, in the world
	const s16(*m)[3] = body.m;
	o[0] = me.x + ((m[0][0] * x + m[0][1] * y + m[0][2] * z) >> 8);
	o[1] = me.y + ((m[1][0] * x + m[1][1] * y + m[1][2] * z) >> 8) - 104 * 16;
	o[2] = me.z + ((m[2][0] * x + m[2][1] * y + m[2][2] * z) >> 8);
}
static void drift(Node *n, int lift, int k) {
	int g = gust(), f = isin(now * 97 + k * 211) + (isin(now * 171 + k * 333) >> 1);
	int a[3] = {(g * lift >> 21) + (f * lift >> 23), 6 - (g * lift >> 23) + (f * lift >> 23), (g * lift >> 22) + (f * lift >> 24)};
	for (int i = 0; i < 3; i++) {
		int v = n->p[i] - n->q[i];
		n->q[i] = n->p[i];
		n->p[i] += clamp(v - (v >> 4), -900, 900) + a[i];
	}
	// Outside the body.
	int h = me.y - n->p[1];
	if (h < 60) n->p[1] = me.y - 60;
	int dx = (n->p[0] - me.x) >> 4, dz = (n->p[2] - me.z) >> 4, d = dx * dx + dz * dz, r = h > 168 * 16 ? 18 : 27;
	if (d < r * r && d) {
		d = isqrt(d << 8);
		n->p[0] = me.x + dx * r * 256 / d, n->p[2] = me.z + dz * r * 256 / d;
	}
}
static void pull(Node *a, Node *b, int len, int fixed) { // len in units
	int d[3], q = 0;
	for (int i = 0; i < 3; i++) d[i] = b->p[i] - a->p[i], q += (d[i] >> 4) * (d[i] >> 4);
	int l = len * len, k = (l << 12) / (q + l + 1) - 2048; // about (len / d - 1) / 2
	for (int i = 0; i < 3; i++) {
		int m = clamp(d[i], -8000, 8000) * k >> 12;
		if (fixed) b->p[i] += m * 2;
		else a->p[i] -= m, b->p[i] += m;
	}
}
static void cloth(void) {
	static const s8 at[CC][2] = {{-25, 4}, {-20, -14}, {0, -19}, {20, -14}, {25, 4}};
	for (int c = 0; c < CC; c++) anchor(at[c][0], -68, at[c][1], cape[0][c].p);
	for (int r = 1; r < CR; r++)
		for (int c = 0; c < CC; c++) drift(&cape[r][c], 2600 + r * 500, r * 3 + c);
	for (int n = 0; n < 2; n++)
		for (int r = 1; r < CR; r++)
			for (int c = 0; c < CC; c++) {
				pull(&cape[r - 1][c], &cape[r][c], 21, r == 1);
				if (c) pull(&cape[r][c - 1], &cape[r][c], 12 + r * 2, 0);
			}
	for (int s = 0; s < 2; s++) {
		anchor(-9 + s * 5, -78, -16, scarf[0][s].p);
		for (int k = 1; k < SC; k++) drift(&scarf[k][s], 9000 + k * 300, k * 2 + s * 5);
		for (int n = 0; n < 2; n++)
			for (int k = 1; k < SC; k++) pull(&scarf[k - 1][s], &scarf[k][s], 15, k == 1);
	}
}
static void cloth_reset(void) {
	Node *n = &cape[0][0];
	for (int i = 0; i < CR * CC; i++) {
		int c = i % CC - 2, r = i / CC;
		n[i].p[0] = n[i].q[0] = me.x + c * 12 * 16, n[i].p[1] = n[i].q[1] = me.y - (172 - r * 20) * 16, n[i].p[2] = n[i].q[2] = me.z - (30 + r * 6) * 16;
	}
	for (int k = 0; k < SC; k++)
		for (int s = 0; s < 2; s++) scarf[k][s].p[0] = scarf[k][s].q[0] = me.x + k * 200, scarf[k][s].p[1] = scarf[k][s].q[1] = me.y - 180 * 16, scarf[k][s].p[2] = scarf[k][s].q[2] = me.z - 300;
}

static void turned(Mat *o, int yaw, int tilt) { // about y, then its own x (forward down)
	int s = isin(yaw), c = icos(yaw), st = isin(tilt), ct = icos(tilt);
	o->m[0][0] = c, o->m[0][1] = -(s * st >> 12), o->m[0][2] = s * ct >> 12;
	o->m[1][0] = 0, o->m[1][1] = ct, o->m[1][2] = st;
	o->m[2][0] = -s, o->m[2][1] = -(c * st >> 12), o->m[2][2] = c * ct >> 12;
}
static void part(int yaw, int tilt, int x, int y, int z) { // the GTE at a joint; x, y, z in units
	Mat w;
	turned(&w, yaw, tilt);
	mul(&w, &view, &w);
	gte_load(&w, x, y, z);
}

#ifdef PROF // scanlines each part of a frame took, for a look at memory
static volatile int prof[10];
#define MARK(n) (prof[n] = R16(0x1f801110) - prof_at, prof_at = R16(0x1f801110))
static int prof_at;
#else
#define MARK(n) ((void)0)
#endif

static void draw_me(void) {
	int swing = isin(me.phase) * me.speed >> 9, lean = me.speed * 3 >> 1; // speed 0..64
	int bob = iabs(isin(me.phase)) * me.speed >> 16;
	int x = me.x >> 4, y = (me.y >> 4) - 2 + bob, z = me.z >> 4, s = isin(me.yaw), c = icos(me.yaw);
	if (me.air) swing = 300;
	turned(&body, me.yaw, lean);
	part(me.yaw, lean, x, y - 104, z);
	MODEL(TORSO);
	s32 p[3];
	anchor(0, -78, 2, p);
	part(me.yaw, lean >> 1, p[0] >> 4, (p[1] >> 4) + bob, p[2] >> 4);
	MODEL(HEAD);
	for (int k = -1; k <= 1; k += 2) {
		int hx = x + (k * 12 * c >> 12), hz = z - (k * 12 * s >> 12), a = swing * k * 3 / 4;
		int bend = me.air ? 420 : clamp((icos(me.phase) * k * me.speed >> 9) + me.speed * 2, 0, 600);
		// A limb hangs down: tilting it forward carries its end back.
		part(me.yaw, -a, hx, y - 104, hz);
		MODEL(THIGH);
		int reach = isin(a) * 52 >> 12, drop = icos(a) * 52 >> 12;
		part(me.yaw, bend - a, hx + (reach * s >> 12), y - 104 + drop, hz + (reach * c >> 12));
		MODEL(SHIN);
		anchor(k * 32, -66, 0, p);
		part(me.yaw, a - lean, p[0] >> 4, (p[1] >> 4) + bob, p[2] >> 4);
		MODEL(ARM);
	}
	// Cloth, in the world.
	static Seen cs[CR][CC], ss[SC][2];
	gte_load(&view, 0, 0, 0);
	Vert v;
	for (int r = 0; r < CR; r++)
		for (int k = 0; k < CC; k++) {
			Node *n = &cape[r][k], *m = &cape[r][k ? k - 1 : 1];
			int g = clamp(110 + ((n->p[2] - m->p[2]) * (k ? 1 : -1) >> 2) - r * 6, 50, 190);
			v.x = n->p[0] >> 4, v.y = n->p[1] >> 4, v.z = n->p[2] >> 4;
			v.lit = v.flat = g * 2 / 5 | (g * 5 / 8) << 8 | g * 7 / 6 << 16;
			project(&cs[r][k], &v);
		}
	for (int r = 1; r < CR; r++)
		for (int k = 1; k < CC; k++) quad(&cs[r - 1][k - 1], &cs[r - 1][k], &cs[r][k - 1], &cs[r][k], T_NONE, 4, 0, 0);
	for (int t = 0; t < 2; t++) {
		for (int k = 0; k < SC; k++) {
			Node *n = &scarf[k][t], *m = &scarf[k ? k - 1 : 1][t];
			int g = clamp(200 + ((n->p[1] - m->p[1]) >> 2), 120, 250);
			v.x = n->p[0] >> 4, v.z = n->p[2] >> 4;
			v.lit = v.flat = g | (g * 7 / 16) << 8 | (g / 8) << 16;
			for (int e = 0; e < 2; e++) v.y = (n->p[1] >> 4) + (e ? 9 : -8), project(&ss[k][e], &v);
		}
		for (int k = 1; k < SC; k++) quad(&ss[k - 1][0], &ss[k][0], &ss[k - 1][1], &ss[k][1], T_NONE, 4, 0, -2);
	}
	// The shadow, on the ground.
	int sx[4], sy[4], ok = 1;
	for (int k = 0; k < 4; k++) {
		int px = x + (k & 1 ? 34 : -34), pz = z + (k & 2 ? -34 : 34);
		ok &= see(px, floor_at(px, pz) - 3, pz, &sx[k], &sy[k]) > NEAR;
	}
	if (ok && room()) {
		int d = see(x, floor_at(x, z) - 3, z, &sx[0], &sy[0]) >> 3;
		u32 *q = next;
		(void)see(x - 34, floor_at(x - 34, z + 34) - 3, z + 34, &sx[0], &sy[0]);
		q[1] = 0xe1000400 | PAGE | 2 << 5;
		q[2] = 0x2a303030;
		for (int k = 0; k < 4; k++) q[3 + k] = (sx[k] & 0xffff) | sy[k] << 16;
		link(q, 6, d - 6);
	}
}

static void draw_shards(void) {
	for (int i = 0; i < N_SHARDS; i++) {
		if (got >> i & 1) continue;
		int y = shards[i].y + (isin(now * 24 + i * 500) >> 9), sx, sy;
		if (iabs(shards[i].z - eye[2]) > 11000) continue;
		int z = see(shards[i].x, y, shards[i].z, &sx, &sy);
		if (z < NEAR || z > 11000) continue;
		part(now * 32 + i * 400, 0, shards[i].x, y, shards[i].z);
		MODEL(SHARD);
		add_glow(sx, sy, H * 90 / z, 0x305878, (z >> 3) + 6);
	}
	// The lamp, once it burns, and its two beams.
	if (lit) {
		int sx, sy, z = see(LAMP_X, LAMP_Y, LAMP_Z, &sx, &sy), a = now * 12;
		if (z >= NEAR) {
			add_glow(sx, sy, H * (500 + (isin(now * 40) >> 7)) / z, 0xa0d8ff, z / 8 - 40);
			for (int k = 0; k < 2; k++, a += 2048) {
				int x[4], y[4], ok = 1;
				for (int e = 0; e < 4; e++) {
					int r = e & 2 ? 3400 : 60, w = e & 1 ? 70 : -70;
					ok &= see(LAMP_X + (isin(a + w) * r >> 12), LAMP_Y + (e & 1 ? 1 : -1) * (r >> 4), LAMP_Z + (icos(a + w) * r >> 12), &x[e], &y[e]) > NEAR;
				}
				if (!ok || !room()) continue;
				u32 *q = next;
				q[1] = 0xe1000400 | PAGE | 1 << 5;
				q[2] = 0x3a406878, q[3] = (x[0] & 0xffff) | y[0] << 16;
				q[4] = 0x406878, q[5] = (x[1] & 0xffff) | y[1] << 16;
				q[6] = 0, q[7] = (x[2] & 0xffff) | y[2] << 16;
				q[8] = 0, q[9] = (x[3] & 0xffff) | y[3] << 16;
				link(q, 9, z / 8 - 60);
			}
		}
	}
}

// -------------------------------------------------------------------- play

static void begin(int m) {
	mode = m;
	got = count = lit = frames_played = message = 0;
	me.z = 5 * M * 16, me.x = (edge_at(5 * M) - 6 * M) * 16;
	me.y = floor_at(me.x >> 4, me.z >> 4) * 16;
	me.vx = me.vy = me.vz = me.speed = me.air = 0;
	me.yaw = cam_yaw = 0;
	turned(&body, 0, 0);
	cloth_reset();
}

#ifdef WALK
// A build that plays itself, to test the way through: on to the next shard,
// around what stands in the way, with jumps to the high ones.
static void walk(int first) {
	static int stuck, away, was_x, was_z;
	int i = 0, x = LAMP_X, z = LAMP_Z, y = 0;
	while (i < N_SHARDS && got >> i & 1) i++;
	if (i < N_SHARDS) x = shards[i].x, z = shards[i].z, y = shards[i].y;
	int dx = x - (me.x >> 4), dz = z - (me.z >> 4), far = iabs(dx) + iabs(dz), a = iatan(dx, dz) - cam_yaw;
	stuck = iabs(me.x - was_x) + iabs(me.z - was_z) < 24 && me.speed > 20 ? stuck + 1 : 0, was_x = me.x, was_z = me.z;
	if (stuck > 20) stuck = 0, away = 40;
	if (away) away--, a += 1100;
	pad.lx = isin(a) >> 5, pad.ly = -icos(a) >> 5;
	int jump = i < N_SHARDS && y < (me.y >> 4) - 200 && far < 500 && me.vy < 0;
	pad.held = jump || me.air ? CROSS : 0;
	if (first && i < N_SHARDS && !me.air && y < (me.y >> 4) - 200 && far < 420) pad.held = CROSS, pad.was = 0;
}
#endif

static void tick(int first) { // one vblank
	now++;
#ifdef WALK
	if (mode == PLAY) walk(first);
#endif
	int turn = pad.rx * 24 / 100 + (pad.held & R1 ? 22 : 0) - (pad.held & L1 ? 22 : 0);
	cam_yaw += turn;
	cam_pitch = clamp(cam_pitch + pad.ry / 20, -40, 330);
	int x = pad.lx, y = pad.ly;
	if (!x && !y) x = !!(pad.held & RIGHT) * 127 - !!(pad.held & LEFT) * 127, y = !!(pad.held & DOWN) * 127 - !!(pad.held & UP) * 127;
	if (mode != PLAY) x = y = 0;
	int want = 0;
	if (x || y) {
		int dir = cam_yaw + iatan(x, -y), d = ((dir - me.yaw + 2048) & 4095) - 2048;
		me.yaw += clamp(d, -90, 90);
		want = clamp(isqrt(x * x + y * y) / 2, 0, 62);
		if (!pad.rx && iabs(d) < 1500) cam_yaw += clamp((((me.yaw - cam_yaw + 2048) & 4095) - 2048) / 90, -8, 8);
	}
	me.speed += clamp(want - me.speed, -4, 3);
	if (mode == PLAY) {
		frames_played += lit ? 0 : 1;
		if (first && hit(CROSS) && !me.air) me.vy = -120, me.air = 1, play(V_STEP + 1, 1, 0x600, 0x1200, 0x1200, 0x5fc080ff);
	}
	int glide = me.air && me.vy > 0 && (pad.held & CROSS);
	me.vy = clamp(me.vy + 4, -200, glide ? 20 : 150);
	if (glide) me.speed = clamp(me.speed + 4, 0, 70);
	me.x += isin(me.yaw) * me.speed >> 12, me.z += icos(me.yaw) * me.speed >> 12;
	if (me.air) me.x += gust() >> 10;
	me.y += me.vy;
	me.phase += me.speed * 5 / 4;
	// Walls, pillars and the ends of the path.
	int px = me.x >> 4, pz = me.z >> 4, e = edge_at(pz);
	for (int i = 0; i < N_BLOCKS; i++) {
		int dx = px - blocks[i].x, dz = pz - blocks[i].z, r = blocks[i].r + 24;
		if (iabs(dx) >= r || iabs(dz) >= r || dx * dx + dz * dz >= r * r) continue;
		int d = isqrt(dx * dx + dz * dz) + 1;
		px = blocks[i].x + dx * r / d, pz = blocks[i].z + dz * r / d;
		me.x = px * 16, me.z = pz * 16;
	}
	me.z = clamp(me.z, 2 * M * 16, 192 * M * 16);
	if (px < e - 17 * M) me.x = (e - 17 * M) * 16;
	px = me.x >> 4, pz = me.z >> 4;
	int f = floor_at(px, pz) * 16;
	if (me.y >= f || (!me.air && f - me.y < 500)) {
		if (me.air && me.vy > 60) play(V_STEP, 1, 0x500, 0x1800, 0x1800, 0x5fc080ff), pad.big = 90;
		me.y = f, me.vy = 0, me.air = 0;
		if (px < e - 40) me.safe[0] = me.x, me.safe[1] = f, me.safe[2] = me.z;
	} else if (f - me.y >= 500) me.air = 1;
	if (me.y > (SEA_Y - 60) * 16 || (px > e + 60 && !me.air)) { // into the sea: back to the path
		me.x = me.safe[0], me.y = me.safe[1] - 600, me.z = me.safe[2], me.vy = 0, me.speed = 0, me.air = 1;
		pad.big = 200;
		cloth_reset();
	}
	static int foot;
	if (!me.air && me.speed > 12 && foot != (me.phase >> 11 & 1)) {
		foot = me.phase >> 11 & 1;
		play(V_STEP, 1, 0x900 + rnd(0x300), 0x900 + rnd(0x400), 0x900 + rnd(0x400), 0x5fc080ff);
	}
	if (mode == PLAY)
		for (int i = 0; i < N_SHARDS; i++) {
			int dx = px - shards[i].x, dy = (me.y >> 4) - 110 - shards[i].y, dz = pz - shards[i].z;
			if (got >> i & 1 || iabs(dx) > 100 || iabs(dy) > 130 || iabs(dz) > 100) continue;
			static const u8 scale[10] = {2, 4, 7, 9, 12, 14, 16, 19, 21, 24};
			got |= 1 << i, bell(scale[count], 0x2400), bell(scale[count] + 7, 0x1000);
			count++, pad.big = 120, message = 100;
		}
	if (mode == PLAY && !lit && iabs(px - LAMP_X) < 5 * M && iabs(pz - LAMP_Z) < 5 * M) {
		if (count == N_SHARDS) {
			lit = now, mode = DONE, pad.big = 255;
			if (!best || frames_played < best) best = frames_played;
			for (int k = 0; k < 5; k++) bell(2 + k * 5, 0x1c00);
		} else message = -60;
	}
	if (message > 0) message--;
	if (message < 0) message++;
	if (!(now & 3) && pad.big) pad.big = pad.big > 40 ? pad.big - 40 : 0;
	turned(&body, me.yaw, me.speed * 3 >> 1);
	cloth();
}

static void camera(void) {
	static s32 at[3];
	int back = 430, up = 210;
	if (mode == TITLE) cam_yaw = 150 + (isin(now) >> 5), cam_pitch = 60;
	if (mode == DONE) cam_yaw += (((iatan(LAMP_X - (me.x >> 4), LAMP_Z - (me.z >> 4)) - cam_yaw + 2048) & 4095) - 2048) / 40, cam_pitch += (-120 - cam_pitch) / 30, back = 560;
	int s = isin(cam_yaw), c = icos(cam_yaw), sp = isin(cam_pitch), cp = icos(cam_pitch), flat = back * cp >> 12;
	int want[3] = {me.x - s * flat / 256, me.y - (up + (back * sp >> 13)) * 16, me.z - c * flat / 256};
	for (int i = 0; i < 3; i++) {
		int d = want[i] - at[i];
		at[i] += iabs(d) > 16000 ? d : d / 4;
		eye[i] = at[i] >> 4;
	}
	int f = floor_at(eye[0], eye[2]) - 90;
	if (eye[1] > f) eye[1] = f;
	s16(*m)[3] = view.m;
	m[0][0] = c, m[0][1] = 0, m[0][2] = -s;
	m[1][0] = -(s * sp >> 12), m[1][1] = cp, m[1][2] = -(c * sp >> 12);
	m[2][0] = s * cp >> 12, m[2][1] = sp, m[2][2] = c * cp >> 12;
}

static void clock(char *o, int v) {
	int s = v / 60;
	o = digits(o, s / 60, 1), *o++ = ':', o = digits(o, s % 60, 2), *o++ = '.', o = digits(o, v % 60 * 100 / 60, 2), *o = 0;
}
static void hud(int took) {
	char s[24], *p;
	if (mode == TITLE) {
		centred(52, "W I N D W A R D   L I G H T", 0x80d8ff);
		centred(66, "TEN SHARDS, ONE DARK LAMP", 0x808080);
		if (now & 32) centred(196, "PRESS START", 0x80a0ff);
		centred(212, "X: JUMP, HOLD TO GLIDE   L1 R1: LOOK", 0x707070);
		return;
	}
	p = digits(s, count, 2), *p++ = '/', p = digits(p, N_SHARDS, 2), *p = 0;
	text(16, 14, s, message > 0 ? 0x60d0ff : 0x808080);
	clock(s, frames_played);
	text(262, 14, s, 0x808080);
	if (mode == DONE && now - lit > 90) {
		centred(40, "THE LIGHT BURNS AGAIN", 0x80d8ff);
		p = s, *p++ = 'B', *p++ = 'E', *p++ = 'S', *p++ = 'T', *p++ = ' ', clock(p, best);
		centred(54, s, 0x808080);
		if (now & 32) centred(200, "PRESS START", 0x80a0ff);
	}
	if (message < 0) centred(180, "THE LAMP NEEDS ALL TEN SHARDS", 0x80a0ff);
	if (pad.held & SELECT) p = digits(s, prims, 4), *p++ = ' ', p = digits(p, 60 / (took ? took : 1), 2), *p = 0, text(16, 26, s, 0x808080);
}

static void video_init(void) {
	GP1 = 0;
	GP1 = 0x04000002; // DMA to the GPU
	GP1 = 0x08000001; // 320x240, NTSC, 15 bits
	GP1 = 0x06000000 | 0x260 | (0x260 + 2560) << 12;
	GP1 = 0x07000000 | 16 | 256 << 10;
	DPCR |= 0x800;
	GP1 = 0x01000000;
	GP0 = 0x02000000, GP0 = 0, GP0 = 511 << 16 | 1008; // clear all of it
	gpu_wait();
	GP0 = 0xa0000000, GP0 = 320, GP0 = 128 << 16 | 256;
	const u32 *t = ASSET(u32, TEXTURES);
	for (int i = 0; i < 128 * 128; i++) {
		if (!(i & 7)) while (!(GP1 & 1 << 26) && !(GP1 & 1 << 28)) {}
		GP0 = t[i];
	}
	GP1 = 0x03000000;
}

int main(void) {
	ground = ASSET(Vert, GROUND), cells = ASSET(u8, CELLS), props = ASSET(Prop, PROPS), blocks = ASSET(Block, BLOCKS), shards = ASSET(Point, SHARDS);
	EnterCriticalSection();
	I_MASK = 0;
	int e = OpenEvent(0xf2000003, 2, 0x1000, on_vblank); // the counter of vblanks
	EnableEvent(e);
	StartRCnt(0xf2000003);
	ChangeClearRCnt(3, 1);
	ExitCriticalSection();
	video_init();
	gte_init();
	sound_init();
	music_start(0);
	begin(TITLE);
#ifdef PROF
	R16(0x1f801114) = 0x100;
#endif
	int last = vblanks, took = 1;
	for (;;) {
		MARK(0);
		pad_read();
		MARK(1);
		if (hit(START) && mode != PLAY) {
			begin(PLAY);
			if (song) music_start(0);
			bell(14, 0x1800);
		}
		for (int i = 0; i < took; i++) tick(i == 0);
		if (lit && !song && now - lit > 60) music_start(1);
		music_loop(took);
		int g = gust();
		SPU(V_WIND * 16) = g * 5 >> 4, SPU(V_WIND * 16 + 2) = g * 3 >> 4;
		SPU(V_GUST * 16) = (g > 5000 ? g - 5000 : 0) >> 1, SPU(V_GUST * 16 + 2) = g > 4600 ? g - 4600 : 0;
		SPU(V_WIND * 16 + 4) = 0x500 + (g >> 4) + me.speed * 6;
		camera();
		MARK(2);

		table = ot[buffer], next = packets[buffer], prims = 0;
		DMA(6, 0) = (u32)&table[OT - 1], DMA(6, 1) = OT;
		DPCR |= 0x8000000;
		DMA(6, 2) = 0x11000002;
		while (DMA(6, 2) & 1 << 24) {}
		ctc2(21, (haze & 255) << 4);
		ctc2(22, (haze >> 8 & 255) << 4);
		ctc2(23, (haze >> 16) << 4);
		hud(took);
		draw_me();
		MARK(3);
		draw_shards();
		draw_props();
		MARK(4);
		draw_ground();
		MARK(5);
		draw_sea();
		draw_sky();
		MARK(6);

		gpu_wait();
		MARK(7);
		int seen_at = vblanks;
		while (vblanks == seen_at) {}
		took = clamp(vblanks - last, 1, 4), last = vblanks;
		// Show the picture just drawn; draw the next in the other half.
		GP1 = 0x05000000 | (buffer ? 0 : 240) << 10;
		int y = buffer ? 240 : 0;
		GP0 = 0xe3000000 | y << 10;
		GP0 = 0xe4000000 | (y + 239) << 10 | 319;
		GP0 = 0xe5000000 | y << 11;
		GP0 = 0xe6000000;
		GP0 = 0xe1000400 | PAGE;
		DMA(2, 0) = (u32)&table[OT - 1], DMA(2, 1) = 0;
		DMA(2, 2) = 0x01000401;
		buffer ^= 1;
	}
}
