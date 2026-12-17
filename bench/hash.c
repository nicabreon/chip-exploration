// SPDX-License-Identifier: Apache-2.0
// Hash table with open addressing (linear probing), 1024 slots: insert 512
// random keys, then look up 1024 keys, half of them present. Pointer-like
// indexing into a table, unpredictable branches.
#include "common.h"

#define SLOTS 1024
#define KEYS 512
static uint32_t key[SLOTS];
static uint32_t val[SLOTS];

static uint32_t h(uint32_t k) {
    k ^= k >> 16;
    k ^= k << 7;
    k ^= k >> 11;
    return k & (SLOTS - 1);
}

static void put(uint32_t k, uint32_t v) {
    uint32_t s = h(k);
    while (key[s] != 0 && key[s] != k) s = (s + 1) & (SLOTS - 1);
    key[s] = k;
    val[s] = v;
}

static int get(uint32_t k, uint32_t *v) {
    uint32_t s = h(k);
    while (key[s] != 0) {
        if (key[s] == k) {
            *v = val[s];
            return 1;
        }
        s = (s + 1) & (SLOTS - 1);
    }
    return 0;
}

int main(void) {
    uint32_t seed = rng;
    for (int i = 0; i < KEYS; i++) put(xs() | 1u, (uint32_t)i);
    uint32_t c = 0, hits = 0, v;
    rng = seed;  // the same keys again, each followed by a new one
    for (int i = 0; i < KEYS; i++) {
        uint32_t k = xs() | 1u;
        uint32_t m = (k ^ 0x9e3779b9u) | 1u;
        // mix in the key and add: an XOR of rotated 0..511 alone cancels
        if (get(k, &v)) {
            hits++;
            c = rotl(c, 5) + (v ^ k);
        }
        if (get(m, &v)) {
            hits++;
            c = rotl(c, 5) + (v ^ m ^ 0xffffu);
        }
    }
    done(c ^ (hits << 20));
    return 0;
}
