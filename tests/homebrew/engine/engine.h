// A small PS2 engine for the homebrew test discs: display and vsync, VIF1
// display lists into the VU1 programs of vu1.vsm, textures, the disc archive,
// pads, saves and sound. One frame is built while the one before is drawn.
#pragma once
#include <tamtypes.h>
#include <kernel.h>

typedef float vec4[4] __attribute__((aligned(16)));
typedef float mat4[4][4] __attribute__((aligned(16))); // columns: m[3] is the translation

// ------------------------------------------------------------------- math
#define PI 3.14159265f
void mat_identity(mat4 m);
void mat_mul(mat4 out, mat4 a, mat4 b); // a * b, on VU0
void mat_apply(vec4 out, mat4 m, const vec4 v); // m * v, on VU0
void mat_place(mat4 m, float x, float y, float z, float turn, float scale);
void mat_rot_x(mat4 m, float a);
void mat_rot_y(mat4 m, float a);
void mat_rot_z(mat4 m, float a);
void mat_move(mat4 m, float x, float y, float z); // m * translation
float fsin(float a);
float fcos(float a);
float fsqrt(float x);
float frand(void); // 0..1
static inline float fclamp(float x, float a, float b) { return x < a ? a : x > b ? b : x; }
static inline float flerp(float a, float b, float t) { return a + (b - a) * t; }
static inline float smooth(float a, float b, float x) {
	float t = fclamp((x - a) / (b - a), 0, 1);
	return t * t * (3 - 2 * t);
}

// ------------------------------------------------------------------ video
#define PSMCT32 0x00
#define PSMCT24 0x01
#define PSMCT16 0x02
#define PSMCT16S 0x0a
#define PSMT8 0x13
#define PSMT4 0x14
#define PSMZ32 0x30
#define PSMZ24 0x31
#define PSMZ16 0x32
#define PSMZ16S 0x3a

typedef struct {
	int width, height; // of the frame drawn
	int psm, zpsm;
	int pal; // 50 Hz, 512 lines
	int field; // each frame is one field of the picture: draw half its lines
	int dither;
	int low; // 240 lines, not interlaced
} Video;

extern Video video;
extern int back; // the buffer being built for, 0 or 1
extern u32 fb_page[2], z_page; // in 8 KB pages
extern volatile u32 vblanks;
void video_init(const Video *v);
int vram_alloc(int bytes, int align_blocks); // the first 64-word block
// Ends the list, waits for the last one and a vblank, shows it, starts this one.
void frame_end(void);
extern int frame_field; // with video.field: the lines this list's frame will be shown on
extern int frame_no;

// ----------------------------------------------------------- display lists
#define GS_PRIM 0x00
#define GS_RGBAQ 0x01
#define GS_ST 0x02
#define GS_UV 0x03
#define GS_XYZF2 0x04
#define GS_XYZ2 0x05
#define GS_TEX0_1 0x06
#define GS_CLAMP_1 0x08
#define GS_TEX1_1 0x14
#define GS_XYOFFSET_1 0x18
#define GS_PRMODECONT 0x1a
#define GS_TEXCLUT 0x1c
#define GS_MIPTBP1_1 0x34
#define GS_MIPTBP2_1 0x36
#define GS_TEXA 0x3b
#define GS_FOGCOL 0x3d
#define GS_TEXFLUSH 0x3f
#define GS_SCISSOR_1 0x40
#define GS_ALPHA_1 0x42
#define GS_DIMX 0x44
#define GS_DTHE 0x45
#define GS_COLCLAMP 0x46
#define GS_TEST_1 0x47
#define GS_PABE 0x49
#define GS_FBA_1 0x4a
#define GS_FRAME_1 0x4c
#define GS_ZBUF_1 0x4e
#define GS_BITBLTBUF 0x50
#define GS_TRXPOS 0x51
#define GS_TRXREG 0x52
#define GS_TRXDIR 0x53
#define GS_FINISH 0x61

#define PRIM_STRIP 4
#define PRIM_FAN 5
#define PRIM_SPRITE 6
#define PRIM_IIP (1 << 3)
#define PRIM_TME (1 << 4)
#define PRIM_FGE (1 << 5)
#define PRIM_ABE (1 << 6)
#define PRIM_FST (1 << 8)

// ALPHA: ((A - B) * C >> 7) + D; A, B, D: 0 source, 1 frame, 2 zero. C: 0 source, 1 frame, 2 fix
#define ALPHA(a, b, c, d, fix) ((u64)(a) | (b) << 2 | (c) << 4 | (d) << 6 | (u64)(fix) << 32)
#define BLEND_MIX ALPHA(0, 1, 0, 1, 0)
#define BLEND_ADD ALPHA(0, 2, 0, 1, 0)
#define BLEND_SUB ALPHA(2, 0, 0, 1, 0)
// TEST: alpha test (greater or equal, else keep the frame), z test
#define TEST_Z (1 << 16 | 2 << 17) // greater or equal
#define TEST_ZALWAYS (1 << 16 | 1 << 17)
#define TEST_CUT(ref) (1 | 5 << 1 | (ref) << 4)
#define SCISSOR(x0, y0, x1, y1) ((u64)(x0) | (u64)(x1) << 16 | (u64)(y0) << 32 | (u64)(y1) << 48)

#define PRELIT 0
#define LIT 2
#define POINTS 4
#define BATCH 78

typedef struct {
	u64 tex0, tex1, mip1, mip2;
	int w, h;
} Texture;

typedef struct {
	float mid[3], radius;
	u32 tris, verts, batches, program;
	u32 chain[]; // a DMA chain to call
} Mesh;

extern u32 *dl; // where the list being built goes on
extern int tris_drawn;
void dl_regs(const u64 *pairs, int n); // {value, register} n times, after everything drawn so far
void dl_reg(u64 value, int reg);
void dl_consts(int addr, const void *data, int qwords); // VU1 memory, once its program ends
void dl_call(const void *chain);
void dl_target(int page, int width, int height, int psm, int zmask); // draw there, whole
void dl_back(void); // draw to the back buffer
void dl_clear(int r, int g, int b);

typedef struct {
	mat4 view; // world to camera, z forward
	mat4 clip; // world to clip space, x and y over w within the guard band
	vec4 eye, dir;
	float focal, znear, zfar;
	vec4 plane[4]; // the sides of the view, inward
} Camera;
extern Camera cam;
void camera_look(const float *eye, const float *at, float focal, float znear, float zfar);
void camera_consts(float fog_near, float fog_far); // fog 0 at far
int camera_sees(const float *mid, float radius);
int camera_point(float *out, const float *p); // GS pixels; 0 when behind

void draw_state(int prim, const Texture *t, u64 alpha, u64 test, int zwrite);
void draw_texcoords(float s, float t, float scale); // times scale, plus {s, t}
typedef struct {
	float dir[3][4], color[3][4], ambient[4];
} Lights;
extern Lights lights;
void draw_mesh(const Mesh *m, mat4 place); // prelit
void draw_lit(const Mesh *m, mat4 place, const float *tint); // tint: rgb, 1 as is, w alpha 128 full

// A batch filled in by the EE: n vertices of a strip, or n particles.
typedef struct {
	float (*pos)[4]; // w: 0, or 2048 to start a strip
	u32 *color; // PRELIT, POINTS: rgba; LIT: signed normal bytes
	s16 *uv; // 1/4096ths, 2 a vertex (4 for POINTS)
	int n, program;
} Batch;
Batch batch(int program, int n);
void batch_done(Batch *b); // b->n may have shrunk
static inline u32 rgba(int r, int g, int b, int a) { return r | g << 8 | b << 16 | (u32)a << 24; }
static inline u32 normal8(float x, float y, float z) {
	return ((int)(x * 127) & 255) | ((int)(y * 127) & 255) << 8 | ((int)(z * 127) & 255) << 16;
}

// ------------------------------------------------------------- 2D, in frame pixels
void hud_begin(void);
void rect(float x0, float y0, float x1, float y1, u32 color, u64 alpha);
void sprite(const Texture *t, float x0, float y0, float x1, float y1, float u0, float v0, float u1, float v1, u32 color, u64 alpha);
void text(float x, float y, float size, u32 color, const char *s); // capitals; size 1 is 16 by 20
float text_width(float size, const char *s);
void text_mid(float y, float size, u32 color, const char *s);

// ------------------------------------------------------------------- disc
void boot(void); // the IOP and its modules
void pak_load(const char *name); // the whole archive
void *pak_file(const char *name);
int pak_size(const char *name);
Texture texture(const char *name, float lod_k); // to VRAM; level of detail = log2(depth) + lod_k
extern Texture font;

// ------------------------------------------------------------------ input
typedef struct {
	u32 held, pressed;
	float lx, ly, rx, ry; // -1..1, 0 within the dead zone
} Input;
extern Input input;
void input_init(void);
void input_read(void);

// ------------------------------------------------------------------ saves
// One file on card 1, read and written by a thread of its own.
typedef enum { SAVE_IDLE, SAVE_BUSY, SAVE_OK, SAVE_NONE, SAVE_FAILED } Save_State;
extern volatile Save_State save_state;
void save_init(const char *dir, const char *title);
void save_write(const void *data, int size);
void save_read(void *data, int size);

// ------------------------------------------------------------------ sound (iop/wind.c)
void sound_init(const char *bank);
void sound_play(int sound, float volume, float pan, float pitch);
void sound_loop(int slot, int sound, float volume, float pitch); // held; volume 0 stops
void sound_music(int song, float volume); // 0 none
void sound_flush(void); // once a frame: the calls above, sent together
