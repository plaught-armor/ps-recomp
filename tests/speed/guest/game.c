// Guest programs for the speed page (web/speed): C written for this test,
// compiled for the R5900 (build.sh), no game's code. Each entry point does a
// fixed amount of work per lap and returns a checksum, which must be the
// same interpreted, compiled and on every device.
//
//   logic: what a game's own code looks like: branches, calls, tables, byte
//          and halfword loads, a sort, a hash table, LZ unpacking, a CRC and
//          creatures that change state.
//   maths: FPU and VU0 work: quaternions to matrices, matrix products,
//          a vector normalised, spheres against planes, points through a matrix.
typedef unsigned u32;
typedef int i32;
typedef unsigned short u16;
typedef unsigned char u8;
#define NI __attribute__((noinline))

// The R5900 has CVT.W.S (truncating) where MIPS II has TRUNC.W.S, and its
// SQRT.S reads ft where MIPS II's reads fs: both as words here.
static inline i32 ftoi(float x) {
	register float a __asm__("$f20") = x;
	register i32 r __asm__("$2");
	__asm__(".word 0x46000000 | 20<<11 | 21<<6 | 0x24\n\t.word 0x44000000 | 2<<16 | 21<<11" : "=r"(r) : "f"(a) : "$f21");
	return r;
}
static inline float fsqrt(float x) {
	register float a __asm__("$f20") = x;
	register float r __asm__("$f22");
	__asm__(".word 0x46000000 | 20<<16 | 22<<6 | 0x04" : "=f"(r) : "f"(a));
	return r;
}

// ---- logic ----
typedef struct {
	i32 x, y;
	short vx, vy;
	u16 state, timer;
	u8 kind, hp, face, pad;
	i32 target;
	u32 seen;
} Mob;

enum { MOBS = 192, SLOTS = 512, TEXT = 2048 };
static Mob mobs[MOBS];
static u16 slots[SLOTS], next_in[MOBS];
static u8 plain[TEXT + 16], packed[TEXT * 2 + 64], out[TEXT + 64];
static u32 crc_table[256];
static i32 order[MOBS];
static u32 seed;

static NI u32 rnd(void) {
	seed ^= seed << 13;
	seed ^= seed >> 17;
	seed ^= seed << 5;
	return seed;
}

static NI u32 cell(i32 x, i32 y) {
	return ((u32)(x >> 12) * 73u ^ (u32)(y >> 12) * 151u) & (SLOTS - 1);
}

static NI void grid(void) {
	for (int i = 0; i < SLOTS; i++) slots[i] = 0xffff;
	for (int i = 0; i < MOBS; i++) {
		u32 c = cell(mobs[i].x, mobs[i].y);
		next_in[i] = slots[c];
		slots[c] = (u16)i;
	}
}

static NI i32 nearest(int self) {
	Mob *m = &mobs[self];
	i32 best = 0x7fffffff, who = -1;
	for (int dy = -1; dy <= 1; dy++)
		for (int dx = -1; dx <= 1; dx++)
			for (u32 i = slots[cell(m->x + dx * 4096, m->y + dy * 4096)]; i != 0xffff; i = next_in[i]) {
				if ((int)i == self || mobs[i].hp == 0) continue;
				i32 ax = mobs[i].x - m->x, ay = mobs[i].y - m->y;
				if (ax < 0) ax = -ax;
				if (ay < 0) ay = -ay;
				i32 d = ax > ay ? ax + (ay >> 1) : ay + (ax >> 1);
				if (d < best) best = d, who = (i32)i;
			}
	return who;
}

static NI void think(int i) {
	Mob *m = &mobs[i];
	if (m->state == 0) { // wait
		if (m->timer) m->timer--;
		else m->state = 1, m->timer = 10 + (rnd() & 15), m->vx = (short)((rnd() & 511) - 256), m->vy = (short)((rnd() & 511) - 256);
	} else if (m->state == 1) { // wander
		m->x += m->vx, m->y += m->vy;
		if (m->x < 0 || m->x > 0x3ffff) m->vx = -m->vx, m->x += m->vx;
		if (m->y < 0 || m->y > 0x3ffff) m->vy = -m->vy, m->y += m->vy;
		if (((m->timer + i) & 3) == 0 && (m->target = nearest(i)) >= 0) m->state = 2;
		if (m->timer-- == 0) m->state = 0, m->timer = 5;
	} else if (m->state == 2) { // chase
		Mob *t = &mobs[m->target];
		i32 dx = t->x - m->x, dy = t->y - m->y;
		m->vx = (short)(dx > 180 ? 180 : dx < -180 ? -180 : dx);
		m->vy = (short)(dy > 180 ? 180 : dy < -180 ? -180 : dy);
		m->x += m->vx, m->y += m->vy;
		m->face = (u8)((dx > 0) | (dy > 0) << 1);
		if ((u32)(dx + 300) < 600 && (u32)(dy + 300) < 600) {
			if (t->hp) t->hp--;
			m->state = 3, m->timer = 4;
		} else if ((rnd() & 63) == 0) m->state = 0, m->timer = 3;
	} else { // recoil
		m->x -= m->vx >> 1, m->y -= m->vy >> 1;
		if (m->timer-- == 0) m->state = m->hp ? 1 : 0, m->hp = m->hp ? m->hp : 40, m->timer = 8;
	}
	m->seen = (m->seen << 5 | m->seen >> 27) ^ (u32)m->x ^ (u32)m->y << 7;
}

static NI void sort(void) { // by y, as a draw order: a heap
	for (int i = 0; i < MOBS; i++) {
		int k = i;
		i32 key = mobs[i].y << 8 | i;
		while (k > 0 && order[(k - 1) >> 1] < key) order[k] = order[(k - 1) >> 1], k = (k - 1) >> 1;
		order[k] = key;
	}
	for (int n = MOBS - 1; n > 0; n--) {
		i32 key = order[n];
		order[n] = order[0];
		int k = 0;
		for (;;) {
			int c = 2 * k + 1;
			if (c >= n) break;
			if (c + 1 < n && order[c + 1] > order[c]) c++;
			if (order[c] <= key) break;
			order[k] = order[c], k = c;
		}
		order[k] = key;
	}
}

static NI u32 crc(const u8 *p, int n) {
	u32 c = ~0u;
	for (int i = 0; i < n; i++) c = crc_table[(c ^ p[i]) & 255] ^ c >> 8;
	return ~c;
}

static NI int pack(const u8 *s, int n, u8 *d) {
	static u16 last[256];
	u8 *start = d;
	for (int i = 0; i < 256; i++) last[i] = 0;
	for (int i = 0; i < n;) {
		u8 *flags = d++;
		u32 f = 0;
		for (int b = 0; b < 8; b++) {
			if (i >= n) break;
			u32 h = (s[i] * 33u ^ s[i + 1] * 7u ^ s[i + 2]) & 255;
			int at = last[h] - 1, len = 0;
			last[h] = (u16)(i + 1);
			if (at >= 0 && i - at < 4096) while (len < 18 && i + len < n && s[at + len] == s[i + len]) len++;
			if (len >= 3) {
				u32 k = (u32)(i - at - 1) | (u32)(len - 3) << 12;
				*d++ = (u8)k, *d++ = (u8)(k >> 8);
				i += len;
			} else f |= 1u << b, *d++ = s[i++];
		}
		*flags = (u8)f;
	}
	return (int)(d - start);
}

static NI int unpack(const u8 *s, u8 *d, int n) {
	u8 *o = d;
	while (n > 0) {
		u32 f = *s++;
		for (int b = 0; b < 8 && n > 0; b++, f >>= 1) {
			if (f & 1) *d++ = *s++, n--;
			else {
				u32 k = s[0] | (u32)s[1] << 8;
				s += 2;
				int len = (int)(k >> 12) + 3;
				const u8 *q = d - (k & 4095) - 1;
				n -= len;
				while (len-- > 0) *d++ = *q++;
			}
		}
	}
	return (int)(d - o);
}

__attribute__((used, section(".text.entry"))) u32 logic(u32 start, i32 laps) {
	if (start) {
		seed = start;
		for (u32 i = 0; i < 256; i++) {
			u32 c = i;
			for (int k = 0; k < 8; k++) c = c & 1 ? 0xedb88320u ^ c >> 1 : c >> 1;
			crc_table[i] = c;
		}
		for (int i = 0; i < MOBS; i++) {
			Mob *m = &mobs[i];
			m->x = (i32)(rnd() & 0x3ffff), m->y = (i32)(rnd() & 0x3ffff);
			m->vx = m->vy = 0, m->state = 0, m->timer = (u16)(rnd() & 7);
			m->kind = (u8)(i & 3), m->hp = 40, m->face = 0, m->target = 0, m->seen = (u32)i;
		}
		plain[0] = 0;
		for (int i = 0; i < TEXT; i++) plain[i] = (u8)(rnd() & 7 ? plain[i > 40 ? i - 40 : 0] : rnd() >> 9);
	}
	u32 h = 0;
	while (laps-- > 0) {
		grid();
		for (int i = 0; i < MOBS; i++) think(i);
		sort();
		for (int i = 0; i < 16; i++) plain[rnd() & (TEXT - 1)] = (u8)rnd();
		int n = pack(plain, TEXT, packed);
		h = (h << 3 | h >> 29) ^ (u32)unpack(packed, out, TEXT) ^ (u32)n << 16 ^ (u32)order[0] ^ mobs[laps & 127].seen;
		h ^= crc(out, TEXT);
	}
	return h;
}

// ---- maths ----
typedef float V4[4] __attribute__((aligned(16)));
enum { BODIES = 96, POINTS = 16 };
static struct Body { V4 q, pos, vel; } body[BODIES];
static V4 view[4], world[4], both[4], points[POINTS], moved[POINTS];
static float planes[6][4];

static NI void quat_matrix(const float *q, const float *p, V4 *m) {
	float x = q[0], y = q[1], z = q[2], w = q[3];
	m[0][0] = 1 - 2 * (y * y + z * z), m[0][1] = 2 * (x * y + w * z), m[0][2] = 2 * (x * z - w * y), m[0][3] = 0;
	m[1][0] = 2 * (x * y - w * z), m[1][1] = 1 - 2 * (x * x + z * z), m[1][2] = 2 * (y * z + w * x), m[1][3] = 0;
	m[2][0] = 2 * (x * z + w * y), m[2][1] = 2 * (y * z - w * x), m[2][2] = 1 - 2 * (x * x + y * y), m[2][3] = 0;
	m[3][0] = p[0], m[3][1] = p[1], m[3][2] = p[2], m[3][3] = 1;
}

static NI void spin(struct Body *b, float dt) {
	float x = b->q[0], y = b->q[1], z = b->q[2], w = b->q[3];
	float ax = b->vel[0] * dt, ay = b->vel[1] * dt, az = b->vel[2] * dt;
	x += ax * w + ay * z - az * y, y += ay * w + az * x - ax * z, z += az * w + ax * y - ay * x, w -= ax * x + ay * y + az * z;
	float n = 1.0f / fsqrt(x * x + y * y + z * z + w * w);
	b->q[0] = x * n, b->q[1] = y * n, b->q[2] = z * n, b->q[3] = w * n;
	for (int k = 0; k < 3; k++) {
		b->pos[k] += b->vel[k] * dt;
		if (b->pos[k] > 60.0f || b->pos[k] < -60.0f) b->vel[k] = -b->vel[k];
	}
}

static NI int visible(const float *p, float r) {
	for (int k = 0; k < 6; k++)
		if (planes[k][0] * p[0] + planes[k][1] * p[1] + planes[k][2] * p[2] + planes[k][3] < -r) return 0;
	return 1;
}

static NI void mat_mul(V4 *d, V4 *a, V4 *b) { // FPU, as compilers of the time did it
	for (int i = 0; i < 4; i++)
		for (int j = 0; j < 4; j++) d[i][j] = b[i][0] * a[0][j] + b[i][1] * a[1][j] + b[i][2] * a[2][j] + b[i][3] * a[3][j];
}

// VU0 macro mode: d[k] = m * s[k], and the saturated colour-like clamp.
#define LQC2(vf, off, reg) ".word 0xd8000000 | " #reg "<<21 | " #vf "<<16 | " #off "\n\t"
#define SQC2(vf, off, reg) ".word 0xf8000000 | " #reg "<<21 | " #vf "<<16 | " #off "\n\t"
// Specials: sp number, dest xyzw, ft, fs. MULAbc 24, MADDAbc 8; MADDbc 8 has fd.
#define ACCOP(sp, ft, fs) ".word 0x4bc0003c | 1<<21 | " #ft "<<16 | " #fs "<<11 | ((" #sp ")>>2)<<6 | ((" #sp ")&3)\n\t"
#define MADDW(fd, fs, ft) ".word 0x4bc0000b | 1<<21 | " #ft "<<16 | " #fs "<<11 | " #fd "<<6\n\t"
static NI void transform(V4 *d, V4 *m, V4 *s, int n) {
	register V4 *rd __asm__("$8") = d, *rm __asm__("$9") = m, *rs __asm__("$10") = s;
	__asm__ volatile(LQC2(1, 0, 9) LQC2(2, 16, 9) LQC2(3, 32, 9) LQC2(4, 48, 9) : : "r"(rm) : "memory");
	do {
		__asm__ volatile(
			LQC2(5, 0, 10)
			ACCOP(24, 5, 1) ACCOP(9, 5, 2) ACCOP(10, 5, 3) MADDW(6, 4, 5)
			SQC2(6, 0, 8) : : "r"(rd), "r"(rs) : "memory");
		rd++, rs++;
	} while (--n > 0);
}

__attribute__((used, section(".text.entry"))) u32 maths(u32 start, i32 laps) {
	if (start) {
		seed = start;
		for (int i = 0; i < BODIES; i++)
			for (int k = 0; k < 4; k++) {
				body[i].q[k] = (float)(i32)(rnd() & 255) * 0.01f + 0.1f;
				body[i].pos[k] = (float)((i32)(rnd() & 127) - 64) * 0.75f;
				body[i].vel[k] = (float)((i32)(rnd() & 63) - 32) * 0.05f;
			}
		for (int i = 0; i < POINTS; i++)
			for (int k = 0; k < 4; k++) points[i][k] = k == 3 ? 1.0f : (float)((i32)(rnd() & 31) - 16) * 0.125f;
		for (int i = 0; i < 6; i++)
			for (int k = 0; k < 4; k++) planes[i][k] = k == 3 ? 50.0f : (i >> 1) == k ? (i & 1 ? 1.0f : -1.0f) : 0.1f;
		for (int i = 0; i < 4; i++)
			for (int k = 0; k < 4; k++) view[i][k] = i == k ? 1.25f : 0.0625f * (float)(i - k);
	}
	u32 h = 0;
	while (laps-- > 0) {
		for (int i = 0; i < BODIES; i++) {
			spin(&body[i], 0.0166f);
			if (!visible(body[i].pos, 2.0f)) { h += 7; continue; }
			quat_matrix(body[i].q, body[i].pos, world);
			mat_mul(both, view, world);
			transform(moved, both, points, POINTS);
			h = (h << 5 | h >> 27) ^ (u32)ftoi(moved[i & 15][0] * 16.0f) ^ (u32)ftoi(moved[i & 15][1] * 16.0f) << 12;
		}
	}
	return h;
}
