// Math, video, display lists and drawing. See engine.h.
#include "engine.h"
#include <string.h>
#include <malloc.h>

#define REG32(a) (*(volatile u32 *)(a))
#define REG64(a) (*(volatile u64 *)(a))
#define GS_PMODE REG64(0x12000000)
#define GS_SMODE2 REG64(0x12000020)
#define GS_DISPFB2 REG64(0x12000090)
#define GS_DISPLAY2 REG64(0x120000a0)
#define GS_BGCOLOR REG64(0x120000e0)
#define GS_CSR REG64(0x12001000)
#define VIF1_CHCR REG32(0x10009000)
#define VIF1_QWC REG32(0x10009020)
#define VIF1_TADR REG32(0x10009030)
#define D_STAT REG32(0x1000e010)

#define V_NOP 0
#define V_FLUSHE 0x10000000
#define V_FLUSH 0x11000000
#define V_DIRECT(n) (0x50000000 | (n))
#define V_UNPACK(kind, n, addr) ((kind) << 24 | (n) << 16 | (addr))
#define T_CNT 0x10000000
#define T_REF 0x30000000
#define T_CALL 0x50000000
#define T_END 0x70000000

extern u32 vu1_start[], vu1_end[];

// ------------------------------------------------------------------- math

void mat_identity(mat4 m) {
	memset(m, 0, sizeof(mat4));
	m[0][0] = m[1][1] = m[2][2] = m[3][3] = 1;
}

void mat_mul(mat4 out, mat4 a, mat4 b) {
	__asm__ volatile(
		"lqc2 $vf1, 0x00(%1)\n lqc2 $vf2, 0x10(%1)\n lqc2 $vf3, 0x20(%1)\n lqc2 $vf4, 0x30(%1)\n"
		"lqc2 $vf5, 0x00(%2)\n lqc2 $vf6, 0x10(%2)\n lqc2 $vf7, 0x20(%2)\n lqc2 $vf8, 0x30(%2)\n"
		"vmulax.xyzw $ACC, $vf1, $vf5x\n vmadday.xyzw $ACC, $vf2, $vf5y\n vmaddaz.xyzw $ACC, $vf3, $vf5z\n vmaddw.xyzw $vf9, $vf4, $vf5w\n"
		"vmulax.xyzw $ACC, $vf1, $vf6x\n vmadday.xyzw $ACC, $vf2, $vf6y\n vmaddaz.xyzw $ACC, $vf3, $vf6z\n vmaddw.xyzw $vf10, $vf4, $vf6w\n"
		"vmulax.xyzw $ACC, $vf1, $vf7x\n vmadday.xyzw $ACC, $vf2, $vf7y\n vmaddaz.xyzw $ACC, $vf3, $vf7z\n vmaddw.xyzw $vf11, $vf4, $vf7w\n"
		"vmulax.xyzw $ACC, $vf1, $vf8x\n vmadday.xyzw $ACC, $vf2, $vf8y\n vmaddaz.xyzw $ACC, $vf3, $vf8z\n vmaddw.xyzw $vf12, $vf4, $vf8w\n"
		"sqc2 $vf9, 0x00(%0)\n sqc2 $vf10, 0x10(%0)\n sqc2 $vf11, 0x20(%0)\n sqc2 $vf12, 0x30(%0)\n"
		: : "r"(out), "r"(a), "r"(b) : "memory");
}

void mat_apply(vec4 out, mat4 m, const vec4 v) {
	__asm__ volatile(
		"lqc2 $vf1, 0x00(%1)\n lqc2 $vf2, 0x10(%1)\n lqc2 $vf3, 0x20(%1)\n lqc2 $vf4, 0x30(%1)\n lqc2 $vf5, 0x00(%2)\n"
		"vmulax.xyzw $ACC, $vf1, $vf5x\n vmadday.xyzw $ACC, $vf2, $vf5y\n vmaddaz.xyzw $ACC, $vf3, $vf5z\n vmaddw.xyzw $vf6, $vf4, $vf5w\n"
		"sqc2 $vf6, 0x00(%0)\n"
		: : "r"(out), "r"(m), "r"(v) : "memory");
}

float fsqrt(float x) {
	float r;
	__asm__ volatile("sqrt.s %0, %1" : "=f"(r) : "f"(x));
	return r;
}

// Sine by a table of 1024 and a line between its entries.
static float sine[1025];
static void sine_init(void) {
	// Two turns of the angle sum from one small step, kept on the circle.
	float s = 0, c = 1;
	const float ds = 0.006135885f, dc = 0.999981175f; // of 2 pi / 1024
	for (int i = 0; i <= 256; i++) {
		sine[i] = sine[512 - i] = s;
		sine[512 + i] = sine[1024 - i] = -s;
		float n = s * dc + c * ds;
		c = c * dc - s * ds;
		s = n;
	}
	sine[256] = 1, sine[768] = -1, sine[0] = sine[512] = sine[1024] = 0;
}
float fsin(float a) {
	a *= 1024 / (2 * PI);
	int i = (int)a;
	if (a < 0) i--;
	float f = a - i;
	i &= 1023;
	return sine[i] + (sine[i + 1] - sine[i]) * f;
}
float fcos(float a) { return fsin(a + PI / 2); }

float frand(void) {
	static u32 r = 12345;
	r = r * 1664525 + 1013904223;
	return (r >> 9) * (1.0f / 8388608);
}

void mat_place(mat4 m, float x, float y, float z, float turn, float scale) {
	float s = fsin(turn) * scale, c = fcos(turn) * scale;
	mat_identity(m);
	m[0][0] = c, m[0][2] = -s;
	m[1][1] = scale;
	m[2][0] = s, m[2][2] = c;
	m[3][0] = x, m[3][1] = y, m[3][2] = z;
}
static void rot(mat4 m, float a, int i, int j) {
	float s = fsin(a), c = fcos(a);
	for (int k = 0; k < 4; k++) {
		float p = m[i][k], q = m[j][k];
		m[i][k] = p * c + q * s;
		m[j][k] = q * c - p * s;
	}
}
void mat_rot_x(mat4 m, float a) { rot(m, a, 1, 2); }
void mat_rot_y(mat4 m, float a) { rot(m, a, 2, 0); }
void mat_rot_z(mat4 m, float a) { rot(m, a, 0, 1); }
void mat_move(mat4 m, float x, float y, float z) {
	for (int k = 0; k < 4; k++) m[3][k] += m[0][k] * x + m[1][k] * y + m[2][k] * z;
}

// ------------------------------------------------------------------ video

Video video;
int back, frame_field, frame_no, tris_drawn;
u32 fb_page[2], z_page;
volatile u32 vblanks;
static int vram_next; // in blocks
static int vsync_sema;
static volatile int flip_page = -1;

#define LIST_BYTES (1536 * 1024)
static u32 *list[2];
static int list_i;
u32 *dl;

static u64 dispfb(int page) { return page | (u64)(video.width / 64) << 9 | (u64)video.psm << 15; }

static int on_vblank(int cause) {
	(void)cause;
	vblanks++;
	if (flip_page >= 0) {
		// With field output a frame must wait for the field it was drawn for.
		int odd = GS_CSR >> 13 & 1;
		if (!video.field || odd == (flip_page >> 16)) {
			GS_DISPFB2 = dispfb(flip_page & 0xffff);
			flip_page = -1;
			iSignalSema(vsync_sema);
		}
	}
	ExitHandler();
	return 0;
}

static int pages(int w, int h, int psm) { return w / 64 * ((h + (psm & 2 ? 63 : 31)) / (psm & 2 ? 64 : 32)); }

int vram_alloc(int bytes, int align) {
	int at = (vram_next + align - 1) / align * align;
	vram_next = at + (bytes + 255) / 256;
	if (vram_next > 0x4000) for (;;) GS_BGCOLOR = 255; // past the 4 MB: a red border
	return at;
}

static void kick(const u32 *chain) {
	FlushCache(0);
	GS_CSR = 2; // take FINISH back
	D_STAT = 2;
	VIF1_QWC = 0;
	VIF1_TADR = (u32)chain & 0x1fffffff;
	__asm__ volatile("sync.l");
	VIF1_CHCR = 0x145; // chain from memory, tags sent
}

static void list_end(void) {
	dl[0] = T_END | 2, dl[1] = 0, dl[2] = V_FLUSH, dl[3] = V_DIRECT(2);
	dl[4] = 1 | 0x8000, dl[5] = 1 << 28, dl[6] = 0xe, dl[7] = 0;
	dl[8] = 0, dl[9] = 0, dl[10] = GS_FINISH, dl[11] = 0;
	dl += 12;
}

static void wait_drawn(void) {
	while (!(GS_CSR & 2)) {}
	while (VIF1_CHCR & 0x100) {}
}

static void frame_setup(void);

void video_init(const Video *v) {
	video = *v;
	sine_init();
	list[0] = memalign(64, LIST_BYTES);
	list[1] = memalign(64, LIST_BYTES);

	int n = pages(v->width, v->height, v->psm);
	fb_page[0] = 0, fb_page[1] = n, z_page = 2 * n;
	vram_next = (2 * n + pages(v->width, v->height, v->zpsm)) * 32;

	ee_sema_t s = {.init_count = 0, .max_count = 1};
	vsync_sema = CreateSema(&s);

	REG32(0x10003c10) = 1; // VIF1 FBRST
	REG32(0x10003000) = 1; // GIF
	GS_CSR = 0x200;
	__asm__ volatile("sync.p");
	GsPutIMR(0x7f00);
	SetGsCrt(!v->low, v->pal ? 3 : 2, v->field || v->low); // interlaced: whole lines a field, or every other
	GS_SMODE2 = (v->low ? 0 : 1) | (v->field || v->low ? 2 : 0); // the kernel's SetGsCrt does this too, but not every player's
	int lines = v->field ? v->height * 2 : v->height;
	GS_PMODE = 0xff66; // circuit 2 alone
	GS_DISPFB2 = dispfb(fb_page[0]);
	GS_DISPLAY2 = (u64)(v->pal ? 656 : 636) | (u64)((v->pal ? 72 : 50) >> v->low) << 12 | (u64)(2560 / v->width - 1) << 23
		| (u64)2559 << 32 | (u64)(lines - 1) << 44;
	GS_BGCOLOR = 0;

	AddIntcHandler(2 /* VBLANK_S */, on_vblank, 0);
	EnableIntc(2);
	REG32(0x1000e000) = 1; // DMAC on

	// The VU1 programs and the two buffers.
	dl = list[1];
	int words = vu1_end - vu1_start, ops = words / 2, qwc = (words + 3) / 4;
	dl[0] = T_CNT | 1, dl[1] = 0, dl[2] = 0x01000101 /* STCYCL */, dl[3] = 0x05000000 /* STMOD */;
	dl[4] = 0x03000000 | 32 /* BASE */, dl[5] = 0x02000000 | 496 /* OFFSET */, dl[6] = 0x04000000 /* ITOP */, dl[7] = 0x06000000 /* MSKPATH3 off */;
	dl += 8;
	dl[0] = T_CNT | qwc, dl[1] = 0, dl[2] = V_FLUSHE, dl[3] = 0x4a000000 | (ops & 255) << 16;
	memcpy(dl + 4, vu1_start, words * 4);
	dl += 4 + qwc * 4;

	dl_reg(1, GS_PRMODECONT);
	dl_reg(1, GS_COLCLAMP);
	dl_reg(0, GS_PABE);
	dl_reg(0, GS_FBA_1);
	dl_reg((u64)0x80 << 32 | 0x8000 | 0x80, GS_TEXA);
	static const s8 dither[4][4] = {{-4, 2, -3, 3}, {0, -2, 1, -1}, {-3, 3, -4, 2}, {1, -1, 0, -2}};
	u64 dimx = 0;
	for (int i = 0; i < 16; i++) dimx |= (u64)(dither[i / 4][i % 4] & 7) << (4 * i);
	dl_reg(dimx, GS_DIMX);
	dl_reg(v->dither, GS_DTHE);
	for (int i = 0; i < 2; i++) {
		back = i;
		dl_back();
		dl_clear(0, 0, 0);
	}
	list_end();
	kick(list[1]);
	list_i = 0;
	frame_setup();
}

static void frame_setup(void) {
	dl = list[list_i];
	tris_drawn = 0;
	dl_back();
}

void frame_end(void) {
	list_end();
	wait_drawn(); // the list before this one, into the other buffer
	if (frame_no) {
		flip_page = fb_page[back ^ 1] | (frame_field ^ 1) << 16;
		WaitSema(vsync_sema);
	}
	kick(list[list_i]);
	list_i ^= 1;
	back ^= 1;
	frame_field ^= 1;
	frame_no++;
	frame_setup();
}

// ----------------------------------------------------------- display lists

void dl_regs(const u64 *pairs, int n) {
	dl[0] = T_CNT | (n + 1), dl[1] = 0, dl[2] = V_FLUSH, dl[3] = V_DIRECT(n + 1);
	dl[4] = n | 0x8000, dl[5] = 1 << 28, dl[6] = 0xe, dl[7] = 0;
	memcpy(dl + 8, pairs, n * 16);
	dl += 8 + n * 4;
}
void dl_reg(u64 value, int reg) {
	u64 p[2] = {value, reg};
	dl_regs(p, 1);
}
void dl_consts(int addr, const void *data, int n) {
	dl[0] = T_CNT | n, dl[1] = 0, dl[2] = V_FLUSHE, dl[3] = V_UNPACK(0x6c, n, addr);
	memcpy(dl + 4, data, n * 16);
	dl += 4 + n * 4;
}
void dl_call(const void *chain) {
	dl[0] = T_CALL, dl[1] = (u32)chain & 0x1fffffff, dl[2] = 0, dl[3] = 0;
	dl += 4;
}

void dl_target(int page, int w, int h, int psm, int zmask) {
	int half = page == (int)fb_page[back] && video.field && frame_field ? 8 : 0; // the odd field sits half a line lower
	u64 r[] = {
		page | (u64)(w / 64) << 16 | (u64)psm << 24, GS_FRAME_1,
		z_page | (u64)(video.zpsm & 15) << 24 | (u64)(zmask != 0) << 32, GS_ZBUF_1,
		(u64)((2048 - w / 2) * 16) | (u64)((2048 - h / 2) * 16 + half) << 32, GS_XYOFFSET_1,
		SCISSOR(0, 0, w - 1, h - 1), GS_SCISSOR_1,
	};
	dl_regs(r, 4);
}
void dl_back(void) { dl_target(fb_page[back], video.width, video.height, video.psm, 0); }

void dl_clear(int r, int g, int b) {
	int x = (2048 - video.width / 2) * 16, y = (2048 - video.height / 2) * 16;
	u64 q[] = {
		TEST_ZALWAYS, GS_TEST_1,
		z_page | (u64)(video.zpsm & 15) << 24, GS_ZBUF_1,
		PRIM_SPRITE, GS_PRIM,
		rgba(r, g, b, 128), GS_RGBAQ,
		x | (u64)y << 16, GS_XYZ2,
		(x + video.width * 16) | (u64)(y + video.height * 16 + 16) << 16, GS_XYZ2,
		TEST_Z, GS_TEST_1,
	};
	dl_regs(q, 7);
}

// ----------------------------------------------------------------- camera

Camera cam;
Lights lights;
#define GUARD 2000.0f

void camera_look(const float *eye, const float *at, float focal, float zn, float zf) {
	float f[3] = {at[0] - eye[0], at[1] - eye[1], at[2] - eye[2]};
	float l = 1 / fsqrt(f[0] * f[0] + f[1] * f[1] + f[2] * f[2]);
	for (int i = 0; i < 3; i++) f[i] *= l;
	// right is forward x up, and up again right x forward
	l = 1 / fsqrt(f[0] * f[0] + f[2] * f[2]);
	float r[3] = {-f[2] * l, 0, f[0] * l};
	float u[3] = {-r[2] * f[1], r[2] * f[0] - r[0] * f[2], r[0] * f[1]};
	for (int i = 0; i < 3; i++) {
		cam.view[i][0] = r[i], cam.view[i][1] = u[i], cam.view[i][2] = f[i], cam.view[i][3] = 0;
		cam.eye[i] = eye[i], cam.dir[i] = f[i];
	}
	cam.view[3][0] = -(r[0] * eye[0] + r[1] * eye[1] + r[2] * eye[2]);
	cam.view[3][1] = -(u[0] * eye[0] + u[1] * eye[1] + u[2] * eye[2]);
	cam.view[3][2] = -(f[0] * eye[0] + f[1] * eye[1] + f[2] * eye[2]);
	cam.view[3][3] = 1, cam.eye[3] = 1;
	cam.focal = focal, cam.znear = zn, cam.zfar = zf;

	float px = focal * video.width / 2, py = focal * (4.0f / 3) * video.height / 2;
	mat4 p;
	memset(p, 0, sizeof p);
	p[0][0] = px / GUARD, p[1][1] = -py / GUARD;
	p[2][2] = -(zf + zn) / (zf - zn), p[2][3] = 1;
	p[3][2] = 2 * zf * zn / (zf - zn);
	mat_mul(cam.clip, p, cam.view);

	// The view's sides in camera space, |x| px <= z w/2, turned to the world.
	float n[4][3] = {{focal, 0, 1}, {-focal, 0, 1}, {0, focal * 4 / 3, 1}, {0, -focal * 4 / 3, 1}};
	for (int i = 0; i < 4; i++) {
		float k = 1 / fsqrt(n[i][0] * n[i][0] + n[i][1] * n[i][1] + 1);
		float d = 0;
		for (int j = 0; j < 3; j++) {
			cam.plane[i][j] = (r[j] * n[i][0] + u[j] * n[i][1] + f[j]) * k;
			d -= cam.plane[i][j] * eye[j];
		}
		cam.plane[i][3] = d;
	}
}

int camera_sees(const float *c, float r) {
	for (int i = 0; i < 4; i++)
		if (cam.plane[i][0] * c[0] + cam.plane[i][1] * c[1] + cam.plane[i][2] * c[2] + cam.plane[i][3] < -r) return 0;
	float z = cam.view[0][2] * c[0] + cam.view[1][2] * c[1] + cam.view[2][2] * c[2] + cam.view[3][2];
	return z - r < cam.zfar && z + r > cam.znear;
}

int camera_point(float *out, const float *p) {
	vec4 v = {p[0], p[1], p[2], 1}, c;
	mat_apply(c, cam.clip, v);
	if (c[3] < cam.znear) return 0;
	out[0] = c[0] / c[3] * GUARD + video.width / 2;
	out[1] = c[1] / c[3] * GUARD + video.height / 2;
	out[2] = c[3];
	return 1;
}

static float zmax(void) { return video.zpsm & 2 ? 65535.0f : 16777215.0f; }

void camera_consts(float n, float f) {
	float half = zmax() * 0.5f, k = 255 / (f - n);
	float c[8][4] __attribute__((aligned(16))) = {
		{GUARD, GUARD, half * 0.999f, -k}, {2048, 2048, half, k * f}, {0, 0, 0, 0}, {0, 0, 0, 2048}, {255, 2048, 0, 0},
	};
	dl_consts(11, c, 5);
	float size[4] __attribute__((aligned(16))) = {cam.focal * video.width / 4, cam.focal * (4.0f / 3) * video.height / 4, 0, 0};
	dl_consts(18, size, 1);
}

// ---------------------------------------------------------------- drawing

void draw_state(int prim, const Texture *t, u64 alpha, u64 test, int zwrite) {
	u64 r[16], *p = r;
	if (t) {
		*p++ = t->tex0, *p++ = GS_TEX0_1;
		*p++ = t->tex1, *p++ = GS_TEX1_1;
		*p++ = t->mip1, *p++ = GS_MIPTBP1_1;
		*p++ = t->mip2, *p++ = GS_MIPTBP2_1;
		prim |= PRIM_TME;
	}
	*p++ = alpha, *p++ = GS_ALPHA_1;
	*p++ = test, *p++ = GS_TEST_1;
	*p++ = z_page | (u64)(video.zpsm & 15) << 24 | (u64)!zwrite << 32, *p++ = GS_ZBUF_1;
	dl_regs(r, (p - r) / 2);
	u64 tag[2] __attribute__((aligned(16))) = {
		(u64)1 << 46 | (u64)prim << 47 | (u64)3 << 60, GS_ST | GS_RGBAQ << 4 | GS_XYZF2 << 8,
	};
	dl_consts(16, tag, 1);
	draw_texcoords(0, 0, 1);
}
void draw_texcoords(float s, float t, float scale) {
	float v[4] __attribute__((aligned(16))) = {s, t, scale, 0};
	dl_consts(17, v, 1);
}

void draw_mesh(const Mesh *m, mat4 place) {
	mat4 c;
	mat_mul(c, cam.clip, place);
	dl_consts(0, c, 4);
	dl_call(m->chain);
	tris_drawn += m->tris;
}

void draw_lit(const Mesh *m, mat4 place, const float *tint) {
	float c[11][4] __attribute__((aligned(16)));
	mat_mul(c, cam.clip, place);
	float k = 1 / (127 * fsqrt(place[0][0] * place[0][0] + place[0][1] * place[0][1] + place[0][2] * place[0][2]));
	for (int a = 0; a < 3; a++) {
		for (int l = 0; l < 3; l++)
			c[4 + a][l] = k * (place[a][0] * lights.dir[l][0] + place[a][1] * lights.dir[l][1] + place[a][2] * lights.dir[l][2]);
		c[4 + a][3] = 0;
	}
	for (int l = 0; l < 4; l++) {
		const float *s = l < 3 ? lights.color[l] : lights.ambient;
		for (int i = 0; i < 3; i++) c[7 + l][i] = s[i] * tint[i];
		c[7 + l][3] = l < 3 ? 0 : tint[3];
	}
	dl_consts(0, c, 11);
	dl_call(m->chain);
	tris_drawn += m->tris;
}

Batch batch(int program, int n) {
	int uvw = program == POINTS ? 2 : 1;
	Batch b = {.n = n, .program = program};
	u32 cn = n << 16;
	dl[2] = 0x01000103, dl[3] = 0x6c008001 | cn;
	b.pos = (float(*)[4])(dl + 4);
	u32 *p = dl + 4 + 4 * n;
	*p++ = (program == LIT ? 0x6e008002 : 0x6e00c002) | cn;
	b.color = p;
	p += n;
	*p++ = (uvw == 2 ? 0x6d008003 : 0x65008003) | cn;
	b.uv = (s16 *)p;
	return b;
}

// The shape was laid out for the n batch() got, so fewer only counts fewer.
void batch_done(Batch *b) {
	int uvw = b->program == POINTS ? 2 : 1;
	int made = b->color - (u32 *)b->pos - 1;
	made /= 4;
	u32 *p = (u32 *)b->uv + made * uvw;
	*p++ = 0x01000101;
	*p++ = 0x60018000;
	*p++ = b->n;
	*p++ = 0x14000000 | b->program;
	while ((p - dl) & 3) *p++ = 0;
	dl[0] = T_CNT | ((p - dl) / 4 - 1), dl[1] = 0;
	if (b->n < 1) return;
	dl = p;
	tris_drawn += b->program == POINTS ? 2 * b->n : b->n - 2;
}

// --------------------------------------------------------------------- 2D

static u64 hud[2048];
static int hud_n;
static int hx, hy;
static void hud_send(void) {
	if (hud_n) dl_regs(hud, hud_n / 2);
	hud_n = 0;
}
static void put(u64 v, int r) { hud[hud_n++] = v, hud[hud_n++] = r; }
void hud_begin(void) {
	hx = (2048 - video.width / 2) * 16, hy = (2048 - video.height / 2) * 16;
	put(TEST_ZALWAYS, GS_TEST_1);
	put(z_page | (u64)(video.zpsm & 15) << 24 | (u64)1 << 32, GS_ZBUF_1);
	hud_send();
}
static u64 at(float x, float y) { return (hx + (int)(x * 16)) | (u64)(hy + (int)(y * 16)) << 16; }
static u64 uv(float u, float v) { return (int)(u * 16) | (u64)(int)(v * 16) << 16; }
void rect(float x0, float y0, float x1, float y1, u32 c, u64 alpha) {
	put(alpha, GS_ALPHA_1);
	put(PRIM_SPRITE | PRIM_ABE, GS_PRIM);
	put(c, GS_RGBAQ);
	put(at(x0, y0), GS_XYZ2);
	put(at(x1, y1), GS_XYZ2);
	hud_send();
	tris_drawn += 2;
}
static void quad(float x0, float y0, float x1, float y1, float u0, float v0, float u1, float v1) {
	put(uv(u0, v0), GS_UV);
	put(at(x0, y0), GS_XYZ2);
	put(uv(u1, v1), GS_UV);
	put(at(x1, y1), GS_XYZ2);
	tris_drawn += 2;
}
static void sprites(const Texture *t, u32 c, u64 alpha) {
	put(t->tex0, GS_TEX0_1);
	put(1 << 5 | 1 << 6, GS_TEX1_1);
	put(alpha, GS_ALPHA_1);
	put(PRIM_SPRITE | PRIM_ABE | PRIM_TME | PRIM_FST, GS_PRIM);
	put(c, GS_RGBAQ);
}
void sprite(const Texture *t, float x0, float y0, float x1, float y1, float u0, float v0, float u1, float v1, u32 c, u64 alpha) {
	sprites(t, c, alpha);
	quad(x0, y0, x1, y1, u0, v0, u1, v1);
	hud_send();
}
#define PITCH 11.5f
float text_width(float size, const char *s) { return strlen(s) * PITCH * size; }
void text(float x, float y, float size, u32 color, const char *s) {
	float yk = video.field ? 0.5f : 1;
	for (int pass = 0; pass < 2; pass++) {
		sprites(&font, pass ? color : rgba(0, 0, 0, (color >> 24) * 5 / 8), BLEND_MIX);
		float px = x + (pass ? 0 : 1.5f), py = y + (pass ? 0 : 1.5f * yk);
		for (const char *p = s; *p; p++, px += PITCH * size) {
			int c = *p >= 'a' && *p <= 'z' ? *p - 32 : *p;
			c -= 32;
			if (c > 0 && c < 64 && hud_n < 2000) quad(px, py, px + 16 * size, py + 20 * size * yk, c % 16 * 16, c / 16 * 20, c % 16 * 16 + 16, c / 16 * 20 + 20);
		}
		hud_send();
	}
}
void text_mid(float y, float size, u32 color, const char *s) { text((video.width - text_width(size, s)) / 2, y, size, color, s); }
