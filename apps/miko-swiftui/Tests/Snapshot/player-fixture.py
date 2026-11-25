#!/usr/bin/env python3
"""Emit the fixed RGBA preview used by the player screenshot cases."""

import struct
import sys
import time

width, height = 360, 640
pixels = bytearray()
for y in range(height):
    fy = y / (height - 1)
    for x in range(width):
        fx = x / (width - 1)
        if fy < 0.05:
            rgb = (20, 170, 120)
        elif 0.14 <= fx <= 0.86 and 0.22 <= fy <= 0.78:
            rgb = (58 + 60 * fx, 74 + 80 * fy, 120 + 70 * fx)
        else:
            rgb = (12 + 34 * fy, 16 + 48 * fx, 34 + 60 * fy)
        pixels.extend((*map(int, rgb), 255))

frame = b"JFR1" + struct.pack(">IIII", width, height, 0, len(pixels)) + pixels
try:
    for _ in range(3):
        sys.stdout.buffer.write(frame)
        sys.stdout.buffer.flush()
        time.sleep(0.04)
    for _ in sys.stdin:
        pass
except BrokenPipeError:
    pass
