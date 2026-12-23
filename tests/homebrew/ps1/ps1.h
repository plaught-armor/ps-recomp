// The machine, as far as the game uses it.
typedef signed char s8;
typedef unsigned char u8;
typedef short s16;
typedef unsigned short u16;
typedef int s32;
typedef unsigned int u32;

#define R32(a) (*(volatile u32 *)(a))
#define R16(a) (*(volatile u16 *)(a))
#define R8(a) (*(volatile u8 *)(a))
#define I_STAT R32(0x1f801070)
#define I_MASK R32(0x1f801074)
#define GP0 R32(0x1f801810)
#define GP1 R32(0x1f801814)
#define DMA(n, r) R32(0x1f801080 + (n)*16 + (r)*4) // 0 MADR, 1 BCR, 2 CHCR
#define DPCR R32(0x1f8010f0)
#define SPU(r) R16(0x1f801c00 + (r))
#define SPAD ((u8 *)0x1f800000)

int OpenEvent(u32 class, u32 spec, u32 mode, void (*fn)(void));
int EnableEvent(int event);
int StartRCnt(u32 counter);
int ChangeClearRCnt(int counter, int ack);
void FlushCache(void);
int EnterCriticalSection(void);
void ExitCriticalSection(void);

// The GTE. A register is ready two instructions after it is written.
#define mtc2(r, v) __asm__ volatile("mtc2 %0, $" #r : : "r"(v))
#define ctc2(r, v) __asm__ volatile("ctc2 %0, $" #r : : "r"(v))
#define mfc2(r) ({ s32 v_; __asm__ volatile("mfc2 %0, $" #r "\n\tnop" : "=r"(v_)); v_; })
#define gte(op) gte_(op)
#define gte_(op) __asm__ volatile("nop\n\tnop\n\tcop2 " #op)
#define RTPS 0x0180001
#define NCLIP 0x1400006
#define DPCS 0x0780010
