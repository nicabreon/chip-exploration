// SPDX-License-Identifier: Apache-2.0
// Diagnostic for the walker's batches on the board (rtl/board/walk_batch.v),
// run as root under Linux with one free huge page: how long the walker alone
// takes, without the core reading the values, for chains of a chosen length.
// Every key is absent, so each GET reads its bucket and LEN nodes. Layouts:
// "spread" puts the nodes of all chains at random places, "onebank" in one
// DRAM bank (a different row each), "onerow" in one DRAM row (the LiteDRAM
// mapping of the Nexys Video: 16-byte units, 2^10/8 of them in a row, then 8
// banks, then the rows, so a bank repeats every 16 KiB).
// Prints "BD layout len cycles_per_read in_flight_x100 ns_per_get".
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#define Q 2048u
static uint32_t rng = 0x12345678u;
static uint32_t xs(void) { rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5; return rng; }
static uint8_t clean_mem[1 << 20];
int main(void) {
    int f = open("/dev/mem", O_RDWR | O_SYNC), g = open("/proc/self/pagemap", O_RDONLY);
    volatile uint32_t *w = mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, f, 0x13000000);
    uint32_t *m = mmap(0, 2u << 20, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_HUGETLB, -1, 0);
    if ((void *)w == MAP_FAILED || m == MAP_FAILED) { perror("map"); return 1; }
    m[0] = 1;
    uint64_t e = 0;
    if (pread(g, &e, 8, (off_t)((uintptr_t)m / 4096 * 8)) != 8) return 1;
    uint32_t pa = (uint32_t)((e & ((1ull << 55) - 1)) << 12);
    // node k is at 1 MiB + 32 k; buckets and arrays below
    uint32_t *key = m, *bkt = m + 16384, *val = m + 32768, *buck = m + 49152, *node = m + 262144;
    static const char *name[] = {"spread", "onebank", "onerow"};
    static uint8_t used[32768];
    for (int lay = 0; lay < 3; lay++)
        for (uint32_t len = 1; len <= 8; len *= 8) {
            memset(used, 0, sizeof used);
            for (uint32_t q = 0; q < 1024; q++) {
                uint32_t next = 0;
                for (uint32_t i = 0; i < len; i++) {
                    uint32_t k;
                    if (lay == 0) {
                        do k = xs() & 32767; while (used[k]);
                        used[k] = 1;
                    } else if (lay == 1)
                        k = ((xs() & 63) << 9) | (xs() & 63);     // 64 rows of one bank
                    else
                        k = xs() & 63;                              // one row
                    // onebank and onerow reuse nodes: only their next would clash, so they
                    // are used with chains of one node
                    if (lay && len > 1) break;
                    node[k * 8] = 0xffffffffu;
                    node[k * 8 + 2] = lay ? 0 : next;
                    next = k + 1;
                }
                buck[q] = next;
            }
            if (lay && len > 1) continue;
            for (uint32_t q = 0; q < Q; q++) { key[q] = q; bkt[q] = xs() & 1023; }
            for (uint32_t i = 0; i < sizeof clean_mem; i += 4096) clean_mem[i] = 1;
            for (uint32_t i = 0; i < sizeof clean_mem; i += 64) (void)*(volatile uint8_t *)&clean_mem[i];
            __asm__ volatile("fence" ::: "memory");
            w[0] = pa + (49152u << 2);
            w[1] = pa + (1u << 20);
            w[2] = 5u | (0u << 8) | (1u << 12) | (2u << 16);
            struct timespec a, b;
            w[0x58 / 4] = 0;
            clock_gettime(CLOCK_MONOTONIC, &a);
            *(volatile uint64_t *)(w + 0x20) = (uint64_t)(pa + (16384u << 2)) << 32 | pa;
            *(volatile uint64_t *)(w + 0x22) = (uint64_t)Q << 32 | (pa + (32768u << 2));
            while (w[0x94 / 4]) ;
            uint32_t cyc = w[0x48 / 4], sum = w[0x50 / 4];
            clock_gettime(CLOCK_MONOTONIC, &b);
            long long ns = (b.tv_sec - a.tv_sec) * 1000000000LL + b.tv_nsec - a.tv_nsec;
            uint32_t reads = Q * (1 + len);
            for (uint32_t q = 0; q < Q; q++) if (val[q]) { printf("BD wrong value\n"); return 1; }
            printf("BD %s %u %u.%02u %u %lld\n", name[lay], len, cyc / reads, cyc % reads * 100 / reads,
                   (uint32_t)((uint64_t)sum * 100 / cyc), ns / Q);
        }
    return 0;
}
