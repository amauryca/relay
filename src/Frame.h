#pragma once
#include <stdint.h>
#define RELAY_CAPACITY (4096u * 2160u * 2u)
#define RELAY_SLOTS 12
#define RELAY_PLAYOUT_NS 190000000LL
typedef struct {
    uint32_t width,height,fullRange,matrix;
    int64_t timeNs;
    uint8_t pixels[RELAY_CAPACITY];
} RelayFrame;
typedef struct {
    uint64_t sequence;
    uint32_t active;
    RelayFrame frames[RELAY_SLOTS];
} RelayFrames;
typedef struct { int64_t timeNs; uint32_t size,discontinuity; } RelayAudioPacket;
