// SPDX-License-Identifier: Apache-2.0
// Diagnostic for handing a table to the walker on the board (run as root
// under Linux with one free huge page). The walker reads DRAM directly, so
// what the core wrote last may still be in its cache. Each round writes a new
// value into 8192 nodes, hands the table over in one of five ways, and lets
// the walker read every node: a value of an earlier round is stale.
//   none   nothing: must show stale values, or the test is blind
//   evict  read 1 MiB of other memory (what bench/dram.h did at first)
//   dma    read the nodes through the CPU's coherent port, as the key array of
//          batches whose GETs find nothing (needs no special hardware; slow)
//   hw     the walker's own command (rtl/board/walk_clean.v): registers 0xa0
//          first address, 0xa4 number of lines, 0xa8 lines still to do, 0xac
//          lines it had to read, 0xb0 the region it watches
//   part   the same command after a small change: 1 to 2048 nodes picked at
//          random get a new value, as many others are only read
// Arguments: rounds (default 20), first letters of the ways (default nedhp).
// Prints "CL way rounds stale_values worst_round ns_mean ns_max
// lines_read" (mean, hw and part), and for the
// first stale values of a way (not "none") what a second look gives.
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#define N 8192u
#define NODES (1u << 16)                /* word offsets in the huge page */
#define KEYS (1u << 18)
#define BKTS (KEYS + (1u << 14))
#define VALS (KEYS + (2u << 14))
#define ZERO (KEYS + (3u << 14))
#define SINK (KEYS + (4u << 14))
static uint8_t other[1 << 20];
static volatile uint32_t *w;
static uint32_t pa, want[N], seed = 2463534242u;
static uint32_t rnd(void) { seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5; return seed; }
static long long now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000000000LL + t.tv_nsec;
}
static void batch(uint32_t k, uint32_t b, uint32_t v, uint32_t n) {   // word offsets
    __asm__ volatile("fence" ::: "memory");
    *(volatile uint64_t *)(w + 0x20) = (uint64_t)(pa + b * 4) << 32 | (pa + k * 4);
    *(volatile uint64_t *)(w + 0x22) = (uint64_t)n << 32 | (pa + v * 4);
    while (w[0x94 / 4]) ;
    __asm__ volatile("fence" ::: "memory");
}
int main(int argc, char **argv) {
    int rounds = argc > 1 ? atoi(argv[1]) : 20;
    const char *ways = argc > 2 ? argv[2] : "nedhp";
    int f = open("/dev/mem", O_RDWR | O_SYNC), g = open("/proc/self/pagemap", O_RDONLY);
    w = mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, f, 0x13000000);
    uint32_t *m = mmap(0, 2u << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_HUGETLB, -1, 0);
    if ((void *)w == MAP_FAILED || m == MAP_FAILED) { perror("map"); return 1; }
    m[0] = 0;
    uint64_t e = 0;
    if (pread(g, &e, 8, (off_t)((uintptr_t)m / 4096 * 8)) != 8) return 1;
    pa = (uint32_t)((e & ((1ull << 55) - 1)) << 12);
    w[0xb0 / 4] = pa;
    // node i holds key i + 1 and is alone in bucket i + 1; bucket 0 is empty
    for (uint32_t i = 0; i < N; i++) {
        m[i + 1] = i + 1;
        m[NODES + i * 8] = i + 1;
        m[NODES + i * 8 + 2] = 0;
        m[KEYS + i] = i + 1;
        m[BKTS + i] = i + 1;
    }
    memset(m + ZERO, 0, 65536);
    memset(other, 1, sizeof other);
    w[0] = pa;
    w[1] = pa + NODES * 4;
    w[2] = 5u | (0u << 8) | (1u << 12) | (2u << 16);
    for (uint32_t i = 0; i < sizeof other; i += 64) (void)*(volatile uint8_t *)&other[i];
    static const char *name[] = {"none", "evict", "dma", "hw", "part"};
    uint32_t round = 0;
    for (int way = 0; way < 5; way++) {
        if (!strchr(ways, name[way][0])) continue;
        uint32_t stale = 0, worst = 0, shown = 0;
        long long sum = 0, max = 0, lines = 0;
        for (int r = 0; r < rounds; r++) {
            round++;
            for (uint32_t k = way == 4 ? 1 + rnd() % 2048 : N; k-- > 0;) {
                uint32_t i = way == 4 ? rnd() % N : k;
                m[NODES + i * 8 + 1] = want[i] = round << 16 | i;
                if (way == 4) (void)*(volatile uint32_t *)&m[NODES + rnd() % N * 8];
            }
            __asm__ volatile("fence" ::: "memory");
            long long t = now();
            if (way == 1)
                for (uint32_t i = 0; i < sizeof other; i += 64) (void)*(volatile uint8_t *)&other[i];
            if (way == 2)
                for (uint32_t i = 0; i < N * 8; i += 16384) batch(NODES + i, ZERO, SINK, 16384);
            if (way >= 3) {
                *(volatile uint64_t *)(w + 0xa0 / 4) = (uint64_t)(N / 2) << 32 | (pa + NODES * 4);
                while (w[0xa8 / 4]) ;
            }
            t = now() - t;
            sum += t;
            if (way >= 3) lines += w[0xac / 4];
            if (t > max) max = t;
            batch(KEYS, BKTS, VALS, N);
            uint32_t bad = 0;
            for (uint32_t i = 0; i < N; i++) {
                uint32_t v = m[VALS + i], again;
                if (v == want[i]) continue;
                bad++;
                if (way == 0 || shown++ >= 6) continue;
                // the value array late, or DRAM behind the core's cache?
                again = m[VALS + i];
                batch(KEYS, BKTS, SINK, N);
                printf("CL   %s round %d node %u of %u: %08x, value array now %08x, walker again %08x, core %08x\n",
                       name[way], r, i, N, v, again, m[SINK + i], m[NODES + i * 8 + 1]);
            }
            stale += bad;
            if (bad > worst) worst = bad;
        }
        printf("CL %s %d %u %u %lld %lld %lld\n", name[way], rounds, stale, worst, sum / rounds, max, lines / rounds);
        fflush(stdout);
    }
    return 0;
}
