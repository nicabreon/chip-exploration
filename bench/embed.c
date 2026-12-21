// SPDX-License-Identifier: Apache-2.0
// Embedding lookup (docs/structured-memory.md): a table of ROWS rows of 16
// 32-bit values (one 64-byte line each, 1 MiB) in DRAM; Q lookups of random
// rows, each summed (sum pooling) into the result. The indices are the
// input, made before the measured region and kept in on-chip SRAM. Lookups
// are independent of each other, so prefetch hints (-DPREFETCH, system S0+)
// can ask DIST rows ahead.
// With -DPREFETCH -DAMAC, G lookups are in flight as slots, as in
// bench/hashget.c: each slot sums its row, takes the next lookup and
// prefetches its row. Every lookup takes one visit, so they finish in order
// and the result is the same.
#define ROWS 16384u
#define Q 4096u
#define DIST 4u
#ifndef G
#define G 8u                       // AMAC slots, as many as the cache's MSHRs
#endif
#define DRAM_WORDS (ROWS * 16u)
#include "dram.h"

static uint32_t idx[Q];

static uint32_t row_sum(uint32_t r) {
    const uint32_t *row = &DRAMP[r << 4];
    uint32_t s = 0;
    for (uint32_t w = 0; w < 16; w++) s += row[w];
    return s;
}

int main(void) {
    for (uint32_t i = 0; i < ROWS * 16u; i++) DRAMP[i] = xs();
    for (uint32_t q = 0; q < Q; q++) idx[q] = xs() & (ROWS - 1);
    mark();
    uint32_t acc = 0;
#ifdef AMAC
    uint32_t sq[G], next = 0, finished = 0;
    for (uint32_t g = 0; g < G; g++) {
        sq[g] = Q;
        if (next < Q) {
            sq[g] = next;
            PF(&DRAMP[idx[next] << 4]);
            next++;
        }
    }
    while (finished < Q) {
        for (uint32_t g = 0; g < G; g++) {
            uint32_t q = sq[g];
            if (q >= Q) continue;
            acc = rotl(acc, 3) ^ row_sum(idx[q]);
            finished++;
            sq[g] = Q;
            if (next < Q) {
                sq[g] = next;
                PF(&DRAMP[idx[next] << 4]);
                next++;
            }
        }
    }
#else
    for (uint32_t q = 0; q < Q; q++) {
        if (q + DIST < Q) PF(&DRAMP[idx[q + DIST] << 4]);
        acc = rotl(acc, 3) ^ row_sum(idx[q]);
    }
#endif
    done(acc);
    return 0;
}
