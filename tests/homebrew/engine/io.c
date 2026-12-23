// The disc, pads, saves and sound. See engine.h.
#include "engine.h"
#include <string.h>
#include <malloc.h>
#include <iopcontrol.h>
#include <sifrpc.h>
#include <loadfile.h>
#include <libcdvd.h>
#include <libpad.h>
#include <libmc.h>
#include "../iop/wind.h"

static void halt(u32 color) { // a colour on the border says what is wrong
	*(volatile u64 *)0x12000000 = 0; // no circuit: only the background colour
	*(volatile u64 *)0x120000e0 = color;
	for (;;) SleepThread();
}

// ------------------------------------------------------------------- disc

static char *pak;

void boot(void) {
	SifInitRpc(0);
	while (!SifIopReset("", 0)) {}
	while (!SifIopSync()) {}
	SifInitRpc(0);
	SifLoadFileInit();
	SifLoadModule("rom0:XSIO2MAN", 0, NULL);
	SifLoadModule("rom0:XMCMAN", 0, NULL);
	SifLoadModule("rom0:XMCSERV", 0, NULL);
	SifLoadModule("rom0:XPADMAN", 0, NULL);
	// libcdvd probes cdvdfsv with an empty CDDA read unless it knows the
	// version; players before that was answered hang there. The buffers here
	// are whole cache lines, so either version's layout reads the same.
	extern int initVersionCdvdfsv;
	sceCdInit(SCECdINIT);
	if (!initVersionCdvdfsv) initVersionCdvdfsv = 0x200;
}

void pak_load(const char *name) {
	sceCdlFILE f;
	static char path[32];
	strcpy(path, "\\");
	strcat(path, name);
	strcat(path, ";1");
	for (int tries = 0; !sceCdSearchFile(&f, path);)
		if (++tries > 100) halt(0x0000ff);
	int sectors = (f.size + 2047) / 2048;
	pak = memalign(64, sectors * 2048);
	sceCdRMode mode = {.trycount = 0, .spindlctrl = SCECdSpinNom, .datapattern = SCECdSecS2048};
	SyncDCache(pak, pak + sectors * 2048);
	for (int at = 0; at < sectors; at += 256) { // 512 KB a read, as a loading screen would
		int n = sectors - at < 256 ? sectors - at : 256;
		do {
			while (!sceCdRead(f.lsn + at, n, pak + at * 2048, &mode)) sceCdSync(0);
			sceCdSync(0);
		} while (sceCdGetError() != SCECdErNO);
	}
	InvalidDCache(pak, pak + sectors * 2048);
	if (memcmp(pak, "CAPE", 4)) halt(0x00ff00);
}

typedef struct {
	char name[24];
	u32 offset, size;
} Entry;

static Entry *entry(const char *name) {
	int n = ((int *)pak)[1];
	Entry *e = (Entry *)(pak + 16);
	for (int i = 0; i < n; i++)
		if (!strcmp(e[i].name, name)) return &e[i];
	halt(0xff0000);
	return NULL;
}
void *pak_file(const char *name) { return pak + entry(name)->offset; }
int pak_size(const char *name) { return entry(name)->size; }

// --------------------------------------------------------------- textures

Texture font;

// One image to VRAM through the GIF's own channel (PATH3).
static void upload(const void *data, int block, int bw, int psm, int w, int h, int bytes) {
	static u32 chain[4 * 16] __attribute__((aligned(64)));
	int qwc = (bytes + 15) / 16;
	u64 *q = (u64 *)chain;
	*q++ = 0x10000000 | 6, *q++ = 0;
	*q++ = 4 | (u64)1 << 60, *q++ = 0xe;
	*q++ = (u64)block << 32 | (u64)bw << 48 | (u64)psm << 56, *q++ = GS_BITBLTBUF;
	*q++ = 0, *q++ = GS_TRXPOS;
	*q++ = w | (u64)h << 32, *q++ = GS_TRXREG;
	*q++ = 0, *q++ = GS_TRXDIR;
	*q++ = qwc | 0x8000 | (u64)2 << 58, *q++ = 0;
	*q++ = 0x30000000 | qwc | (u64)((u32)data & 0x1fffffff) << 32, *q++ = 0;
	*q++ = 0x70000000, *q++ = 0;
	FlushCache(0);
	volatile u32 *gif = (volatile u32 *)0x1000a000;
	while (gif[0] & 0x100) {}
	gif[8] = 0; // QWC
	gif[12] = (u32)chain & 0x1fffffff; // TADR
	__asm__ volatile("sync.l");
	gif[0] = 0x105;
	while (gif[0] & 0x100) {}
	while (*(volatile u32 *)0x10003020 & 0xc00) {} // GIF_STAT: a path still sends
}

static int lg(int x) {
	int n = 0;
	while (1 << n < x) n++;
	return n;
}

Texture texture(const char *name, float lod_k) {
	const u32 *h = pak_file(name);
	int psm = h[0], w = h[1], ht = h[2], levels = h[3];
	const u8 *p = (const u8 *)(h + 8);
	Texture t = {.w = w, .h = ht};
	int clut = vram_alloc(psm == PSMT8 ? 1024 : 256, 4);
	upload(p, clut, 1, PSMCT32, psm == PSMT8 ? 16 : 8, psm == PSMT8 ? 16 : 2, psm == PSMT8 ? 1024 : 64);
	p += psm == PSMT8 ? 1024 : 64;
	u64 mip[7] = {0};
	for (int l = 0; l < levels; l++) {
		int lw = w >> l, lh = ht >> l, bytes = psm == PSMT8 ? lw * lh : lw * lh / 2;
		int bw = lw <= 128 ? 2 : lw / 64;
		int at = vram_alloc(bytes, l ? 1 : 32);
		upload(p, at, bw, psm, lw, lh, bytes);
		p += (bytes + 15) & ~15;
		mip[l] = at | (u64)bw << 14;
	}
	t.tex0 = mip[0] | (u64)psm << 20 | (u64)lg(w) << 26 | (u64)lg(ht) << 30 | (u64)1 << 34 | (u64)clut << 37 | (u64)1 << 61;
	t.tex1 = (levels - 1) << 2 | 1 << 5 | (levels > 1 ? 4 : 1) << 6 | (u64)((int)(lod_k * 16) & 0xfff) << 32;
	t.mip1 = mip[1] | mip[2] << 20 | mip[3] << 40;
	t.mip2 = mip[4] | mip[5] << 20 | mip[6] << 40;
	return t;
}

// ------------------------------------------------------------------ input

Input input;
static char pad_buf[256] __attribute__((aligned(64)));

void input_init(void) {
	padInit(0);
	padPortOpen(0, 0, pad_buf);
}

static float stick(u8 v) {
	float x = (v - 127.5f) / 127.5f;
	return x > 0.2f ? (x - 0.2f) / 0.8f : x < -0.2f ? (x + 0.2f) / 0.8f : 0;
}

void input_read(void) {
	static int asked;
	struct padButtonStatus b;
	u32 was = input.held;
	int st = padGetState(0, 0);
	memset(&input, 0, sizeof input);
	if (st != PAD_STATE_STABLE && st != PAD_STATE_FINDCTP1) {
		asked = 0;
		return;
	}
	if (!asked) {
		padSetMainMode(0, 0, PAD_MMODE_DUALSHOCK, PAD_MMODE_LOCK);
		asked = 1;
		return;
	}
	if (!padRead(0, 0, &b)) return;
	input.held = 0xffff ^ b.btns;
	input.pressed = input.held & ~was;
	if (b.mode >> 4 == 7) {
		input.lx = stick(b.ljoy_h), input.ly = stick(b.ljoy_v);
		input.rx = stick(b.rjoy_h), input.ry = stick(b.rjoy_v);
	}
	if (input.held & PAD_LEFT) input.lx = -1;
	if (input.held & PAD_RIGHT) input.lx = 1;
	if (input.held & PAD_UP) input.ly = -1;
	if (input.held & PAD_DOWN) input.ly = 1;
}

// ------------------------------------------------------------------ saves

extern void *_gp;
volatile Save_State save_state;
static int save_sema;
static char save_dir[32], save_path[64];
static const char *save_title;
static u8 save_buf[1024] __attribute__((aligned(64)));
static int save_size, save_reading;
static void *save_out;
static u8 save_stack[16384] __attribute__((aligned(16)));

static int card(int started) {
	int cmd, r = -1;
	if (started < 0) return started;
	mcSync(0, &cmd, &r);
	return r;
}
static int file_write(const char *name, const void *data, int size) {
	strcpy(save_path, save_dir);
	strcat(save_path, "/");
	strcat(save_path, name);
	int fd = card(mcOpen(0, 0, save_path, 0x0202 /* create, write */));
	if (fd < 0) return fd;
	int n = card(mcWrite(fd, data, size));
	card(mcClose(fd));
	return n == size ? 0 : -1;
}

static void wide(short *out, const char *s, int max) { // ASCII to Shift-JIS full width
	int i = 0;
	for (; *s && i < max - 1; s++, i++) {
		int c = *s, w = 0x8140;
		if (c >= '0' && c <= '9') w = 0x824f + c - '0';
		if (c >= 'A' && c <= 'Z') w = 0x8260 + c - 'A';
		if (c >= 'a' && c <= 'z') w = 0x8281 + c - 'a';
		out[i] = (w >> 8) | (w & 255) << 8;
	}
	out[i] = 0;
}

static int save_make(void) {
	int r = card(mcMkDir(0, 0, save_dir));
	if (r == -4) return 0; // there already
	if (r < 0) return r;
	static mcIcon ic __attribute__((aligned(64)));
	memset(&ic, 0, sizeof ic);
	memcpy(ic.head, "PS2D", 4);
	ic.nlOffset = 16;
	ic.trans = 0x40;
	static const iconIVECTOR bg[4] = {{30, 44, 80, 0}, {30, 44, 80, 0}, {150, 120, 90, 0}, {150, 120, 90, 0}};
	memcpy(ic.bgCol, bg, sizeof bg);
	static const iconFVECTOR ld[3] = {{0.5f, 0.5f, 0.5f, 0}, {0, -0.4f, -0.1f, 0}, {-0.5f, -0.5f, 0.5f, 0}};
	static const iconFVECTOR lc[3] = {{0.6f, 0.5f, 0.4f, 0}, {0.3f, 0.3f, 0.4f, 0}, {0.3f, 0.3f, 0.3f, 0}};
	static const iconFVECTOR amb = {0.4f, 0.4f, 0.4f, 0};
	memcpy(ic.lightDir, ld, sizeof ld);
	memcpy(ic.lightCol, lc, sizeof lc);
	memcpy(ic.lightAmbient, amb, sizeof amb);
	wide((short *)ic.title, save_title, 33);
	strcpy((char *)ic.view, "icon.icn");
	strcpy((char *)ic.copy, "icon.icn");
	strcpy((char *)ic.del, "icon.icn");
	r = file_write("icon.sys", &ic, sizeof ic);
	return r < 0 ? r : file_write("icon.icn", pak_file("icon.icn"), pak_size("icon.icn"));
}

static void save_thread(void *arg) {
	(void)arg;
	int type, space, formatted;
	for (;;) {
		WaitSema(save_sema);
		int r = card(mcGetInfo(0, 0, &type, &space, &formatted));
		if (r < -2 || type != sceMcTypePS2) {
			save_state = SAVE_FAILED;
			continue;
		}
		if (r == -2 || !formatted) {
			save_state = save_reading ? SAVE_NONE : SAVE_FAILED; // never formats a card
			continue;
		}
		if (save_reading) {
			strcpy(save_path, save_dir);
			strcat(save_path, "/progress.dat");
			int fd = card(mcOpen(0, 0, save_path, 1));
			if (fd < 0) {
				save_state = SAVE_NONE;
				continue;
			}
			int n = card(mcRead(fd, save_buf, save_size));
			card(mcClose(fd));
			if (n == save_size) memcpy(save_out, save_buf, save_size);
			save_state = n == save_size ? SAVE_OK : SAVE_NONE;
		} else {
			r = save_make();
			if (r >= 0) r = file_write("progress.dat", save_buf, save_size);
			save_state = r < 0 ? SAVE_FAILED : SAVE_OK;
		}
	}
}

void save_init(const char *dir, const char *title) {
	strcpy(save_dir, dir);
	save_title = title;
	mcInit(MC_TYPE_XMC);
	ee_sema_t s = {.init_count = 0, .max_count = 8};
	save_sema = CreateSema(&s);
	ee_thread_t t = {.func = save_thread, .stack = save_stack, .stack_size = sizeof save_stack, .gp_reg = &_gp, .initial_priority = 0x60};
	ChangeThreadPriority(GetThreadId(), 0x40);
	StartThread(CreateThread(&t), NULL);
}
static void save_start(int reading, int size) {
	save_reading = reading, save_size = size;
	save_state = SAVE_BUSY;
	SignalSema(save_sema);
}
void save_write(const void *data, int size) {
	if (save_state == SAVE_BUSY) return;
	memcpy(save_buf, data, size);
	save_start(0, size);
}
void save_read(void *data, int size) {
	save_out = data;
	save_start(1, size);
}

// ------------------------------------------------------------------ sound

static SifRpcClientData_t wind;
static Wind_Load load __attribute__((aligned(64)));
static Wind_Call calls[2][WIND_CALLS] __attribute__((aligned(64)));
static int call_n, call_i, sound_on;

void sound_init(const char *bank) {
	SifLoadModule("rom0:LIBSD", 0, NULL);
	if (SifLoadModule("cdrom0:\\WIND.IRX;1", 0, NULL) < 0) return;
	for (int i = 0; !wind.server; i++) {
		if (SifBindRpc(&wind, WIND_SID, 0) < 0 || i > 1000) return;
		if (!wind.server) nopdelay();
	}
	const u8 *b = pak_file(bank);
	int size = pak_size(bank) - 256;
	memcpy(load.data, b, 256);
	load.at = 0, load.size = 256;
	SifCallRpc(&wind, WIND_TABLE, 0, &load, sizeof load, NULL, 0, NULL, NULL);
	for (int at = 0; at < size; at += WIND_PIECE) {
		load.at = at, load.size = size - at < WIND_PIECE ? size - at : WIND_PIECE;
		memcpy(load.data, b + 256 + at, load.size);
		SifCallRpc(&wind, WIND_BANK, 0, &load, sizeof load, NULL, 0, NULL, NULL);
	}
	sound_on = 1;
}
static void call(int op, int a, int b, int c, int d) {
	if (call_n < WIND_CALLS) calls[call_i][call_n++] = (Wind_Call){op, a, b, c, d};
}
void sound_play(int s, float vol, float pan, float pitch) {
	float l = fclamp(1 - pan, 0, 1), r = fclamp(1 + pan, 0, 1);
	call(WIND_PLAY, s, vol * l * 0x3fff, vol * r * 0x3fff, pitch * 4096);
}
void sound_loop(int slot, int s, float vol, float pitch) { call(WIND_LOOP, slot, s, vol * 0x3fff, pitch * 4096); }
void sound_music(int song, float vol) { call(WIND_SONG, song, vol * 0x3fff, 0, 0); }
void sound_flush(void) {
	if (!sound_on || !call_n || SifCheckStatRpc(&wind)) return;
	if (call_n < WIND_CALLS) calls[call_i][call_n].op = 0;
	SifCallRpc(&wind, WIND_FRAME, 1 /* no wait */, calls[call_i], sizeof calls[0], NULL, 0, NULL, NULL);
	call_i ^= 1, call_n = 0;
}
