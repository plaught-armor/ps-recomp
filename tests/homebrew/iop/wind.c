// The sound driver, on the IOP over LIBSD: a bank of ADPCM sounds in the
// SPU2's memory, one shots, four held loops, and a small sequencer.
#include <irx.h>
#include <loadcore.h>
#include <thbase.h>
#include <sifcmd.h>
#include <libsd.h>
#include <sysclib.h>
#include <vblank.h>
#include "wind.h"

IRX_ID("wind", 1, 0);

#define SPU_BASE 0x5010
#define SOUNDS 15
#define LOOPS 4 // core 0, voices 0-3
#define SHOT0 4 // core 0, voices 4-23
#define HARP 6 // the bank's harp and pad
#define PAD 7

typedef struct {
	int offset, size, pitch, loop;
} Sound;

static Sound table[SOUNDS + 1];
static int loop_sound[LOOPS], loop_vol[LOOPS], next_shot, next_note;
static int song, song_vol, song_now, tick, step;
static u8 rpc_buf[sizeof(Wind_Load)] __attribute__((aligned(64)));
static u32 rpc_out[4] __attribute__((aligned(16)));

static const short semi[12] = {4096, 4340, 4598, 4871, 5161, 5468, 5793, 6137, 6502, 6889, 7298, 7732};

// Two bars a line, in semitones from A3; 99 rests.
#define __ 99
static const signed char walk[] = {
	5, __, 12, __, 8, __, 17, __, 15, __, 12, __, 8, __, __, __,
	3, __, 10, __, 7, __, 15, __, 12, __, 10, __, 7, __, __, __,
	1, __, 8, __, 5, __, 13, __, 12, __, 8, __, 5, __, 8, __,
	3, __, 10, __, 7, __, 15, __, 19, __, 15, __, 12, __, 10, __,
	5, __, 12, __, 8, 12, 17, __, 20, __, 17, __, 12, __, __, __,
	3, __, 10, __, 7, 10, 15, __, 19, __, 15, __, 10, __, __, __,
	1, __, 8, __, 5, 8, 13, __, 17, __, 13, __, 12, __, 8, __,
	0, __, 7, __, 4, __, 12, __, 16, __, 12, __, 7, __, __, __,
};
static const signed char title[] = {
	-7, __, __, __, 5, __, __, __, 8, __, __, __, 12, __, __, __,
	-11, __, __, __, 1, __, __, __, 5, __, __, __, 8, __, __, __,
	-4, __, __, __, 3, __, __, __, 8, __, __, __, 12, __, 15, __,
	-9, __, __, __, 3, __, __, __, 7, __, __, __, 10, __, __, __,
};
static const signed char lamp[] = {
	5, 8, 12, 17, 20, 17, 12, 8, 1, 5, 8, 13, 17, 13, 8, 5,
	8, 12, 15, 20, 24, 20, 15, 12, 3, 7, 10, 15, 19, 15, 10, 7,
};
static const struct {
	const signed char *note;
	int len, ticks;
} songs[] = {{0, 0, 0}, {title, sizeof title, 15}, {walk, sizeof walk, 13}, {lamp, sizeof lamp, 10}};

static int pitch_of(int base, int n) {
	int oct = 0, p;
	while (n < 0) n += 12, oct--;
	while (n >= 12) n -= 12, oct++;
	p = base * semi[n] >> 12;
	p = oct < 0 ? p >> -oct : p << oct;
	return p > 0x3fff ? 0x3fff : p;
}

static void key(int v, int s, int pitch, int l, int r, int adsr1, int adsr2) {
	sceSdSetParam(v | SD_VPARAM_VOLL, l);
	sceSdSetParam(v | SD_VPARAM_VOLR, r);
	sceSdSetParam(v | SD_VPARAM_PITCH, pitch > 0x3fff ? 0x3fff : pitch);
	sceSdSetParam(v | SD_VPARAM_ADSR1, adsr1);
	sceSdSetParam(v | SD_VPARAM_ADSR2, adsr2);
	sceSdSetAddr(v | SD_VADDR_SSA, SPU_BASE + table[s].offset);
	sceSdSetSwitch((v & 1) | SD_SWITCH_KON, 1 << (v >> 1));
}

static void frame(const Wind_Call *c) {
	int i, v;
	for (i = 0; i < WIND_CALLS && c[i].op; i++) {
		int a = c[i].a, b = c[i].b, p = c[i].c, d = c[i].d;
		switch (c[i].op) {
		case WIND_PLAY:
			if (a < 0 || a >= SOUNDS) break;
			v = SD_VOICE(0, SHOT0 + next_shot);
			next_shot = (next_shot + 1) % 20;
			key(v, a, table[a].pitch * d >> 12, b, p, SD_SET_ADSR1(SD_ADSR_AR_LINEARi, 0, 0, 15), SD_SET_ADSR2(SD_ADSR_SR_LINEARi, 0, SD_ADSR_RR_EXPd, 6));
			break;
		case WIND_LOOP: // {slot, sound, volume, pitch}
			if (a < 0 || a >= LOOPS || b < 0 || b >= SOUNDS) break;
			v = SD_VOICE(0, a);
			if (!p) {
				if (loop_vol[a]) sceSdSetSwitch(0 | SD_SWITCH_KOFF, 1 << a);
			} else if (!loop_vol[a] || loop_sound[a] != b) {
				key(v, b, table[b].pitch * d >> 12, p, p, SD_SET_ADSR1(SD_ADSR_AR_LINEARi, 0x60, 0, 15), SD_SET_ADSR2(SD_ADSR_SR_LINEARi, 0, SD_ADSR_RR_EXPd, 14));
			} else {
				sceSdSetParam(v | SD_VPARAM_VOLL, p);
				sceSdSetParam(v | SD_VPARAM_VOLR, p);
				sceSdSetParam(v | SD_VPARAM_PITCH, table[b].pitch * d >> 12);
			}
			loop_vol[a] = p, loop_sound[a] = b;
			break;
		case WIND_SONG: song = a, song_vol = b; break;
		}
	}
}

static void note(int s, int semitone, int vol, int pan, int adsr1, int adsr2) {
	int v = SD_VOICE(1, next_note);
	next_note = (next_note + 1) % 24;
	key(v, s, pitch_of(table[s].pitch, semitone), vol * (128 - pan) >> 7, vol * (128 + pan) >> 7, adsr1, adsr2);
}

static void sequencer(void *arg) {
	(void)arg;
	for (;;) {
		int n;
		WaitVblankStart();
		if (song != song_now) {
			song_now = song, tick = step = 0;
			sceSdSetSwitch(1 | SD_SWITCH_KOFF, 0xffffff);
			continue;
		}
		if (song_now < 1 || song_now > 3) continue;
		if (tick++ % songs[song_now].ticks) continue;
		n = songs[song_now].note[step % songs[song_now].len];
		if (n != __) {
			note(HARP, n, song_vol * (step & 3 ? 5 : 7) >> 3, (n * 37 & 63) - 32, SD_SET_ADSR1(0, 0, 0, 15), SD_SET_ADSR2(SD_ADSR_SR_LINEARi, 0, SD_ADSR_RR_EXPd, 12));
			if (step % 16 == 0) // the bar's root, held under it
				note(PAD, n - 12 < -14 ? n : n - 12, song_vol >> 2, 0, SD_SET_ADSR1(0, 0x5a, 6, 12), SD_SET_ADSR2(SD_ADSR_SR_LINEARd, 0x54, SD_ADSR_RR_EXPd, 16));
		}
		step++;
	}
}

static void *serve(int fno, void *data, int size) {
	Wind_Load *l = data;
	(void)size;
	switch (fno) {
	case WIND_TABLE: memcpy(table, l->data + 16, sizeof(Sound) * SOUNDS); break;
	case WIND_BANK:
		sceSdVoiceTrans(0, SD_TRANS_WRITE | SD_TRANS_MODE_DMA, l->data, (u32 *)(SPU_BASE + l->at), (l->size + 63) & ~63);
		sceSdVoiceTransStatus(0, 1);
		break;
	case WIND_FRAME: frame(data); break;
	}
	return rpc_out;
}

static void server(void *arg) {
	static SifRpcDataQueue_t queue;
	static SifRpcServerData_t data;
	(void)arg;
	sceSifInitRpc(0);
	sceSifSetRpcQueue(&queue, GetThreadId());
	sceSifRegisterRpc(&data, WIND_SID, serve, rpc_buf, NULL, NULL, &queue);
	sceSifRpcLoop(&queue);
}

static int thread(void (*f)(void *), int priority) {
	iop_thread_t t;
	int id;
	t.attr = TH_C, t.option = 0, t.thread = f, t.stacksize = 0x1000, t.priority = priority;
	id = CreateThread(&t);
	if (id > 0) StartThread(id, NULL);
	return id;
}

int _start(int argc, char *argv[]) {
	sceSdEffectAttr fx;
	int c;
	(void)argc, (void)argv;
	FlushDcache();
	sceSdInit(0);
	for (c = 0; c < 2; c++) {
		sceSdSetParam(c | SD_PARAM_MVOLL, 0x3fff);
		sceSdSetParam(c | SD_PARAM_MVOLR, 0x3fff);
		sceSdSetSwitch(c | SD_SWITCH_VMIXL, 0xffffff);
		sceSdSetSwitch(c | SD_SWITCH_VMIXR, 0xffffff);
	}
	memset(&fx, 0, sizeof fx); // the music plays in a hall
	fx.core = 1, fx.mode = SD_EFFECT_MODE_HALL | SD_EFFECT_MODE_CLEAR;
	sceSdSetAddr(1 | SD_ADDR_EEA, 0x1fffff);
	sceSdSetEffectAttr(1, &fx);
	sceSdSetParam(1 | SD_PARAM_EVOLL, 0x2800);
	sceSdSetParam(1 | SD_PARAM_EVOLR, 0x2800);
	sceSdSetCoreAttr(1 | SD_CORE_EFFECT_ENABLE, 1);
	sceSdSetSwitch(1 | SD_SWITCH_VMIXEL, 0xffffff);
	sceSdSetSwitch(1 | SD_SWITCH_VMIXER, 0xffffff);
	if (thread(server, 0x28) <= 0 || thread(sequencer, 0x20) <= 0) return MODULE_NO_RESIDENT_END;
	return MODULE_RESIDENT_END;
}
