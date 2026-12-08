// SPDX-License-Identifier: Apache-2.0
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

typedef struct { double x, y; } MikoXY;
typedef struct { MikoXY position; double time_ms; } MikoTimedPoint;
typedef struct { MikoXY position; bool finished; } MikoPathSample;
typedef struct { bool down, release; } MikoContactStep;

double miko_pad_axis(double value, double threshold, double gain, bool inverted);
int32_t miko_pad_report_axis(double value, bool trigger);
int32_t miko_pad_hat(double value);
MikoXY miko_stick_target(MikoXY origin, MikoXY direction, double radius, double aspect);
MikoXY miko_aim_move(MikoXY origin, MikoXY current, MikoXY delta, MikoXY size, double sensitivity, double radius);
bool miko_aim_limit(MikoXY origin, MikoXY current, MikoXY size, double radius);
// points is a nonempty, time-ordered buffer borrowed only for this call.
MikoPathSample miko_path_sample(const MikoTimedPoint *points, size_t count, double elapsed_ms);
// Matches MappingPressDecision raw values: 0 ignore, 1 start, 2 stop.
int32_t miko_mapping_press(bool path, bool active, bool held, bool repeated);
MikoContactStep miko_repeat_step(bool down, bool stop);
