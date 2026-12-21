// SPDX-License-Identifier: Apache-2.0
// Stress test of the walker's batches on the board (run as root under Linux
// with one free huge page): the same 8192 GETs over and over on a table that
// does not change, every value checked, while the core does something else:
//   quiet  only waits, reading the busy register
//   sleep  polls once every 50 us or so, from a loop without memory accesses
//   mem    reads and writes 1 MiB of other memory (misses and write-backs)
//   print  writes to the console (system calls, UART interrupts)
// Arguments: seconds for each (default 10), first letters (default qsmp).
// Prints "WS mode batches GETs wrong" and the first wrong answers: the value
// array is filled with eeeeeeee before each batch, so 0 is an answer ("not
// found"), and the same GET is then done again alone.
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
static uint8_t other[1 << 20];
static volatile uint32_t *w;
static uint32_t pa;
static uint32_t val(uint32_t i) { return (i + 1) * 0x9e3779b1u | 1; }
static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec * 1e-9;
}
static void evict(void) { for (uint32_t i = 0; i < sizeof other; i += 64) (void)*(volatile uint8_t *)&other[i]; }
int main(int argc, char **argv) {
    double secs = argc > 1 ? atof(argv[1]) : 10;
    const char *ways = argc > 2 ? argv[2] : "qsmp";
    int f = open("/dev/mem", O_RDWR | O_SYNC), g = open("/proc/self/pagemap", O_RDONLY);
    w = mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, f, 0x13000000);
    uint32_t *m = mmap(0, 2u << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_HUGETLB, -1, 0);
    if ((void *)w == MAP_FAILED || m == MAP_FAILED) { perror("map"); return 1; }
    m[0] = 0;
    uint64_t e = 0;
    if (pread(g, &e, 8, (off_t)((uintptr_t)m / 4096 * 8)) != 8) return 1;
    pa = (uint32_t)((e & ((1ull << 55) - 1)) << 12);
    for (uint32_t i = 0; i < N; i++) {
        m[i + 1] = i + 1;
        m[NODES + i * 8] = i + 1;
        m[NODES + i * 8 + 1] = val(i);
        m[NODES + i * 8 + 2] = 0;
        m[KEYS + i] = i + 1;
        m[BKTS + i] = i + 1;
    }
    memset(other, 1, sizeof other);
    evict();
    evict();
    w[0] = pa;
    w[1] = pa + NODES * 4;
    w[2] = 5u | (0u << 8) | (1u << 12) | (2u << 16);
    static const char *name[] = {"quiet", "sleep", "mem", "print"};
    for (int way = 0; way < 4; way++) {
        if (!strchr(ways, name[way][0])) continue;
        uint32_t batches = 0, wrong = 0, p = 0;
        double end = now() + secs;
        while (now() < end) {
            for (uint32_t i = 0; i < N; i += 2) *(uint64_t *)&m[VALS + i] = 0xeeeeeeeeeeeeeeeeull;
            __asm__ volatile("fence" ::: "memory");
            *(volatile uint64_t *)(w + 0x20) = (uint64_t)(pa + BKTS * 4) << 32 | (pa + KEYS * 4);
            *(volatile uint64_t *)(w + 0x22) = (uint64_t)N << 32 | (pa + VALS * 4);
            while (w[0x94 / 4]) {
                if (way == 1) for (int d = 0; d < 1200; d++) __asm__ volatile("nop");
                if (way == 2) for (int d = 0; d < 64; d++) { other[p]++; p = (p + 4160) & (sizeof other - 1); }
                if (way == 3) if (write(1, "\r", 1) < 0) return 1;
            }
            __asm__ volatile("fence" ::: "memory");
            batches++;
            for (uint32_t i = 0; i < N; i++) {
                uint32_t v = m[VALS + i];
                if (v == val(i)) continue;
                if (wrong++ >= 8) continue;
                *(volatile uint64_t *)(w + 4) = (uint64_t)(i + 1) << 32 | (i + 1);
                uint64_t r = *(volatile uint64_t *)(w + 8);
                printf("WS   %s batch %u GET %u: %08x, now %08x, want %08x; alone %08x\n",
                       name[way], batches, i, v, m[VALS + i], val(i), (uint32_t)(r >> 32));
            }
        }
        printf("WS %s %u %u %u\n", name[way], batches, batches * N, wrong);
        fflush(stdout);
    }
    return 0;
}
