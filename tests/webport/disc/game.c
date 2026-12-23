/* The test's PS1 program: each frame calls the functions of game.S and of
   the overlay it loaded for the frame, notes what they gave in STATUS and
   fills the screen: green while the port says it is all as it should be. */
typedef unsigned int u32;

#define STATUS ((volatile u32 *)0x80020000)
#define SLOT ((volatile u32 *)0x80100000)
#define GP0 (*(volatile u32 *)0x1f801810)
#define GP1 (*(volatile u32 *)0x1f801814)
#define I_STAT (*(volatile u32 *)0x1f801070)
#define OVL_WORDS 16

extern u32 add(u32, u32), tail(u32, u32), loop(u32, u32), change(u32), patched(u32), open_thread(void (*)(void), u32, u32);
extern void thread(void);
extern const u32 ovl_a[], ovl_b[];

static void __attribute__((noinline)) load(const u32 *from) {
	for (int i = 0; i < OVL_WORDS; i++) SLOT[i] = from[i];
}

static void __attribute__((noinline)) vsync(void) {
	while (!(I_STAT & 1)) {}
	I_STAT = ~1u;
}

static void __attribute__((noinline)) fill(u32 color, u32 at, u32 size) {
	GP0 = 0x02000000 | color;
	GP0 = at;
	GP0 = size;
}

void __attribute__((section(".text.main"))) main(void) {
	u32 (*ovl)(u32) = (u32 (*)(u32))0x80100010;
	for (int i = 0; i < 32; i++) STATUS[i] = 0;
	STATUS[17] = open_thread(thread, 0x801e0000, 0);
	GP1 = 0;
	GP1 = 0x06c60260;
	GP1 = 0x07040010;
	GP1 = 0x08000001;
	GP1 = 0x05000000;
	GP1 = 0x03000000;
	for (u32 n = 1;; n++) {
		STATUS[1] = add(n, 7);
		STATUS[2] = tail(n, 1);
		STATUS[3] = loop(5, n);
		STATUS[4] = change(n);
		STATUS[5] = patched(n);
		load(ovl_a);
		STATUS[6] = ovl(n);
		load(ovl_b);
		STATUS[7] = ovl(n);
		STATUS[0] = n;
		fill(STATUS[16] ? 0x208020 : 0x2020c0, 0, 240 << 16 | 320);
		fill(0xffffff, 100 << 16 | (n & 255), 40 << 16 | 16);
		vsync();
	}
}
