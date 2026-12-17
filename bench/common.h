// SPDX-License-Identifier: Apache-2.0
// Shared by the stage-6 B programs (docs/pembanding.md). Each program makes
// its own data with a fixed xorshift seed and ends by reporting one
// checksum: on the host (-DHOST) it prints it, on the RV32 core it stores it
// to 0x10000, which the testbench watches. No multiply or divide: the
// programs run on RV32I.
#include <stdint.h>

#ifdef HOST
#include <stdio.h>
static void done(uint32_t c) { printf("%08x\n", c); }
#else
static void done(uint32_t c) {
    *(volatile uint32_t *)0x00010000u = c;
    for (;;) {
    }
}
#endif

static uint32_t rng = 0x12345678u;
static uint32_t xs(void) {
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
}

static uint32_t rotl(uint32_t x, int k) { return (x << k) | (x >> (32 - k)); }
