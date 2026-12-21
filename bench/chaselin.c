// SPDX-License-Identifier: Apache-2.0
// Pointer chasing after the list is laid out again in software
// (docs/structured-memory.md): the random cycle of bench/chase.c (same seed,
// same nodes), then two measured phases.
// 1. Relayout: walk the old list once and copy each node into a new area in
//    the order of the walk, node k at line k, its next field set to k + 1
//    (the last one back to 0). The list is the only holder of its pointers
//    (indices here), so nothing else needs fixing; in general all of them
//    would.
// 2. Walk the new list once, still by its next fields. Its nodes are now in
//    address order, so a prefetch hint can ask DIST nodes ahead: with
//    -DPREFETCH the walk hints p + DIST, and the relayout hints the
//    destination lines ahead (they are written, and the cache allocates on a
//    write).
// The checksum is that of bench/chase.c: the same values in the same order.
#define N 16384u                   // 1 MiB of nodes each way
#define DIST 8u
#define NEW0 (N * 16u)             // word offset of the new area
#define DRAM_WORDS (2u * N * 16u)
#include "dram.h"

#define NEXT(i) DRAMP[((i) << 4) + 0]
#define VAL(i) DRAMP[((i) << 4) + 1]
#define NNEXT(i) DRAMP[NEW0 + ((i) << 4) + 0]
#define NVAL(i) DRAMP[NEW0 + ((i) << 4) + 1]

int main(void) {
    for (uint32_t i = 0; i < N; i++) {
        NEXT(i) = i;
        VAL(i) = xs();
    }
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
    // phase 1: relayout
    mark();
    uint32_t p = 0;
    for (uint32_t k = 0; k < N; k++) {
        PF(&NNEXT((k + DIST) & (N - 1)));
        uint32_t v = VAL(p), nx = NEXT(p);
        NVAL(k) = v;
        NNEXT(k) = (k + 1) & (N - 1);
        p = nx;
    }
    // phase 2: walk the new list
    mark();
    uint32_t sum = 0;
    p = 0;
    for (uint32_t k = 0; k < N; k++) {
        PF(&NVAL((p + DIST) & (N - 1)));
        sum = rotl(sum, 5) ^ NVAL(p);
        p = NNEXT(p);
    }
    done(sum ^ p);
    return 0;
}
