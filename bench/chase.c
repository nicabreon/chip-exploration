// SPDX-License-Identifier: Apache-2.0
// Pointer chasing through DRAM (docs/memori-struktur.md): N nodes of one
// 64-byte line each, linked in one random cycle (Sattolo's algorithm), then
// walked once round. Every step depends on the one before, so no cache and no
// prefetcher helps the baseline: it is the calibration case of the DRAM model
// (about one DRAM latency per step) and the hardest case for a memory that
// walks the structure itself.
// The build is not measured: a store to 0x10004 marks where the walk begins.
#include "common.h"

#define N 16384u                   // 1 MiB of nodes, 64 times the data cache
#define WORDS 16u                  // 32-bit words per node

#ifdef HOST
static uint32_t nodes_mem[N * WORDS];
#define NODES nodes_mem
static void mark(void) {}
#else
#define NODES ((uint32_t *)0x80000000u)
static void mark(void) { *(volatile uint32_t *)0x00010004u = 1; }
#endif

// next field at word 0, value at word 1
#define NEXT(i) NODES[((i) << 4) + 0]
#define VAL(i) NODES[((i) << 4) + 1]

int main(void) {
    for (uint32_t i = 0; i < N; i++) {
        NEXT(i) = i;
        VAL(i) = xs();
    }
    // Sattolo: i -> NEXT(i) becomes one cycle through all N nodes
    for (uint32_t i = N - 1; i > 0; i--) {
        uint32_t mask = i;
        mask |= mask >> 1;
        mask |= mask >> 2;
        mask |= mask >> 4;
        mask |= mask >> 8;
        mask |= mask >> 16;
        uint32_t j;
        do {
            j = xs() & mask;
        } while (j >= i);
        uint32_t t = NEXT(i);
        NEXT(i) = NEXT(j);
        NEXT(j) = t;
    }
    mark();
    uint32_t p = 0, sum = 0;
    for (uint32_t k = 0; k < N; k++) {
        sum = rotl(sum, 5) ^ VAL(p);
        p = NEXT(p);
    }
    done(sum ^ p);
    return 0;
}
