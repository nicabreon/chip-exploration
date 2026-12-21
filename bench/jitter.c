// SPDX-License-Identifier: Apache-2.0
// Diagnostic for the board's Linux: how often and how long the kernel takes
// the core away from a program. Reads the time CSR (500 kHz) in a loop for
// 400 ms and reports the gaps above 40 us, with cold caches ("cold": the loop
// also walks 1 MiB, as the benchmarks do) and warm.
// Prints "JIT mode gaps total_us longest_us, then period and length of the first".
#include <stdint.h>
#include <stdio.h>
static uint8_t mem[1 << 20];
static inline uint64_t now(void) { uint64_t t; __asm__ volatile("rdtime %0" : "=r"(t)); return t; }
int main(void) {
    for (uint32_t i = 0; i < sizeof mem; i += 4096) mem[i] = 1;
    for (int cold = 0; cold < 2; cold++) {
        static uint32_t at[512], len[512];
        uint32_t n = 0, p = 0, sum = 0, max = 0;
        uint64_t t0 = now(), last = t0, t;
        while ((t = now()) - t0 < 200000) {
            uint32_t d = (uint32_t)(t - last);
            if (d > 20) {
                if (n < 512) { at[n] = (uint32_t)(last - t0); len[n] = d; n++; }
                sum += d;
                if (d > max) max = d;
            }
            last = t;
            if (cold) { (void)*(volatile uint8_t *)&mem[p]; p = (p + 64) & (sizeof mem - 1); }
        }
        printf("JIT %s gaps %u total_us %u longest_us %u |", cold ? "cold" : "warm", n, sum * 2, max * 2);
        for (uint32_t i = 1; i < n && i < 11; i++) printf(" +%u:%u", (at[i] - at[i - 1]) * 2, len[i] * 2);
        printf("\n");
    }
    return 0;
}
