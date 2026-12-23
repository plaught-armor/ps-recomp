// The sound driver's calls, from the EE by SIF RPC.
#pragma once
#define WIND_SID 0x57494e44
#define WIND_PIECE 0x4000
#define WIND_CALLS 24

enum { WIND_TABLE = 1, WIND_BANK, WIND_FRAME }; // RPC functions
enum { WIND_PLAY = 1, WIND_LOOP, WIND_SONG }; // the calls of a WIND_FRAME

typedef struct {
	int at, size, pad[14];
	unsigned char data[WIND_PIECE];
} Wind_Load;

typedef struct {
	int op, a, b, c, d;
} Wind_Call;
