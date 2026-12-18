// SPDX-License-Identifier: Apache-2.0
// Embedding lookup (docs/memori-struktur.md): a table of ROWS rows of 16
// 32-bit values (one 64-byte line each, 1 MiB) in DRAM; Q lookups of random
// rows, each summed (sum pooling) into the result. The indices are the
// input, made before the measured region and kept in on-chip SRAM. Lookups
// are independent of each other, so prefetch hints (-DPREFETCH, system S0+)
// can ask DIST rows ahead.
#define ROWS 16384u
#define Q 4096u
#define DIST 4u
#define DRAM_WORDS (ROWS * 16u)
#include "dram.h"

static uint32_t idx[Q];

int main(void) {
    for (uint32_t i = 0; i < ROWS * 16u; i++) DRAMP[i] = xs();
    for (uint32_t q = 0; q < Q; q++) idx[q] = xs() & (ROWS - 1);
    mark();
    uint32_t acc = 0;
    for (uint32_t q = 0; q < Q; q++) {
        if (q + DIST < Q) PF(&DRAMP[idx[q + DIST] << 4]);
        const uint32_t *row = &DRAMP[idx[q] << 4];
        uint32_t s = 0;
        for (uint32_t w = 0; w < 16; w++) s += row[w];
        acc = rotl(acc, 3) ^ s;
    }
    done(acc);
    return 0;
}
