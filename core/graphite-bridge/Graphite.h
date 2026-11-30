// What core/graphite's Swift library exports: the Carbon the host has nothing
// to forward to, from Graphite (https://github.com/PureSwift/Graphite).
#pragma once

#include <cstdint>

extern "C" {

// --- QuickDraw regions (Sources/B32Graphite/Regions.swift) ------------------
// A region crosses as its record in big-endian bytes: rgnSize, rgnBBox, then
// the scanlines of one that isn't a rectangle. A record result goes in a buffer
// from malloc that the caller frees; the return is its length, or -1 for a
// record that doesn't parse.

enum B32RegionOperation : int32_t { kB32RegionUnion = 0, kB32RegionSect = 1, kB32RegionDiff = 2, kB32RegionXor = 3 };

long b32_region_combine(int32_t operation, const uint8_t *a, long aLength, const uint8_t *b, long bLength,
                        uint8_t **out);
long b32_region_offset(const uint8_t *a, long aLength, int16_t dh, int16_t dv, uint8_t **out);
long b32_region_inset(const uint8_t *a, long aLength, int16_t dh, int16_t dv, uint8_t **out);
// 1 or 0, or -1 for a record that doesn't parse.
int32_t b32_region_contains_point(const uint8_t *a, long aLength, int16_t h, int16_t v);
int32_t b32_region_intersects_rect(const uint8_t *a, long aLength, int16_t top, int16_t left, int16_t bottom,
                                   int16_t right);
int32_t b32_region_equal(const uint8_t *a, long aLength, const uint8_t *b, long bLength);

}  // extern "C"
