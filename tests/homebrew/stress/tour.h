// What the stress scenes share: the start, a flight over the cape, the label.
#pragma once
#include "../engine/world.h"
#include <stdio.h>

extern float now;
void tour_start(const Video *v);
void tour_camera(float speed);
void tour_world(void); // a whole frame of the cape
void tour_end(const char *label); // the label, frames and rate, then frame_end
