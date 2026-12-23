// A PS1 program that saves, for tests/wasi/save.mjs: at its start it reads
// its save from the memory card in slot 1 through the BIOS, says what it
// found, saves the next number, says so, and loops as a game does. Free of
// any library or anyone's code. save.mjs builds it and its disc.
typedef unsigned int u32;

static u32 bios(u32 vector, u32 fn, u32 a, u32 b, u32 c) {
	register u32 r4 __asm__("$4") = a;
	register u32 r5 __asm__("$5") = b;
	register u32 r6 __asm__("$6") = c;
	register u32 r9 __asm__("$9") = fn;
	register u32 r2 __asm__("$2");
	register u32 to __asm__("$10") = vector;
	__asm__ volatile("addiu $29, $29, -24\n\tjalr %1\n\taddiu $29, $29, 24"
		: "=r"(r2), "+r"(to), "+r"(r4), "+r"(r5), "+r"(r6), "+r"(r9) :
		: "$1", "$3", "$7", "$8", "$11", "$12", "$13", "$14", "$15", "$24", "$25", "$31", "memory");
	return r2;
}

#define printf1(text, n) bios(0xa0, 0x3f, (u32)(text), (n), 0)
#define open(name, mode) bios(0xb0, 0x32, (u32)(name), (mode), 0)
#define read(fd, p, n) bios(0xb0, 0x34, (fd), (u32)(p), (n))
#define write(fd, p, n) bios(0xb0, 0x35, (fd), (u32)(p), (n))
#define close(fd) bios(0xb0, 0x36, (fd), 0, 0)

static u32 save[2048]; // one block
volatile u32 turns;

static u32 word(u32 n, u32 i) {
	u32 x = n * 0x9e3779b1u + i * 0x85ebca6bu;
	return x ^ (x >> 15);
}

// Two functions that call nothing, which the converter takes: the build the
// page's run had before a disc without any could start needs one.
__attribute__((noinline)) static void fill(u32 n) {
	u32 i;
	save[0] = n;
	for (i = 1; i < 2048; i++) save[i] = word(n, i);
}

__attribute__((noinline)) static int whole(void) {
	u32 i;
	for (i = 1; i < 2048; i++) if (save[i] != word(save[0], i)) return 0;
	return 1;
}

static u32 load(void) {
	u32 fd = open("bu00:KILLTEST", 1);
	if (fd == ~0u) return 0;
	u32 got = read(fd, save, sizeof save);
	close(fd);
	return got == sizeof save && whole() ? save[0] : ~0u;
}

static void store(u32 n) {
	u32 fd;
	fill(n);
	fd = open("bu00:KILLTEST", 0x200 | 1 << 16);
	if (fd != ~0u) close(fd);
	fd = open("bu00:KILLTEST", 2);
	if (write(fd, save, sizeof save) != sizeof save) printf1("save: the write failed\n", 0);
	close(fd);
}

void main(void) {
	u32 n = load();
	if (n == ~0u) printf1("save: broken\n", 0);
	else if (n == 0) printf1("save: none\n", 0);
	else printf1("save: loaded %d\n", n);
	if (n == ~0u) n = 0;
	store(n + 1);
	printf1("save: saved %d\n", n + 1);
	for (;;) turns++;
}
