// The cape's land, props and sea, shared by the game and some stress scenes.
#pragma once
#include "engine.h"

typedef struct {
	u32 kind; // 0 round (a its radius), 1 a box a by b half sizes, turned
	float x, z, a, b, turn, base, top;
} Solid;
typedef struct {
	u32 mesh;
	float x, y, z, turn, scale;
	u32 pad[2];
} Prop;
typedef struct {
	int props, solids, shards, trail;
	float lamp[4];
	Prop *prop;
	Solid *solid;
	float (*shard)[4], (*path)[4];
} Place;
extern Place place;

extern Texture tx_grass, tx_rock, tx_stone, tx_sea, tx_foam, tx_cloth, tx_plaster, tx_tuft, tx_puff, tx_glow, tx_cloud;
extern const float SUN[3]; // toward it
#define FOG_R 178
#define FOG_G 170
#define FOG_B 168

void world_load(void);
float land_height(float x, float z);
float ground_at(float x, float z, float y); // land or the highest solid no more than a step above y
void push_out(float *p, float r); // from the solids' sides
void world_lights(void);
void world_sky(void);
void world_land(float reach); // the ground, then the props
void world_sea(float t);
void world_foam(float t);
void world_tufts(float reach);
void world_shadow(float x, float y, float z, float r, float strength);
