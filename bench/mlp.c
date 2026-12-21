// SPDX-License-Identifier: Apache-2.0
// Can this core have several cache misses in flight, and what stops it?
// (Linux on the board; built by tools/build-bench-linux.sh, PROGS=mlp.)
// Cold lines of a region are read in groups of k, in an order computed
// without memory accesses, in three ways:
//   dep  each load's address depends on the load before: one miss at a time
//   x0   k loads into x0 (our prefetch), then k real loads of the same lines
//   reg  k loads into k registers, none used before all are issued
// If misses overlap, the time per line of x0 and reg falls as k grows; dep
// is the reference. Regions:
//   64K    16 pages of 4 KiB: more than the 16 KiB L1 cache, but within the
//          reach of a 32-entry data TLB, so few page walks
//   2M     512 pages of 4 KiB: nearly every line needs a page walk
//   2M-hp  the same lines in one 2 MiB huge page (hugetlbfs; needs
//          /proc/sys/vm/nr_hugepages): one TLB entry, no page walks
// Each line "MLP region way k ns_per_line" is the best of 3 runs.
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>

#define LINE 64u
#define HUGE (2u << 20)
#define READS 32768u                   // lines read per run
static volatile uint32_t sink;

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1e9 + t.tv_nsec;
}
// line i of the order: an odd multiplier permutes the lines of a power of two
#define AT(i) (base + (((i) * 40503u) & mask) * LINE)
#define X0(p) __asm__ volatile("lw zero, 0(%0)" : : "r"(p) : "memory")
#define LW(v, p) __asm__ volatile("lw %0, 0(%1)" : "=r"(v) : "r"(p) : "memory")

static double run(const char *base, uint32_t lines, int way, unsigned k) {
    uint32_t mask = lines - 1, sum = 0;
    double t = now();
    if (way == 0) {
        for (uint32_t i = 0; i < READS; i++) {
            uint32_t v;
            LW(v, AT(i) + (sum & 1u));  // the lines hold 0, so sum stays 0
            sum += v;
        }
    } else if (way == 1) {
        for (uint32_t i = 0; i < READS; i += k) {
            for (unsigned j = 0; j < k; j++) X0(AT(i + j));
            for (unsigned j = 0; j < k; j++) { uint32_t v; LW(v, AT(i + j)); sum += v; }
        }
    } else {
        for (uint32_t i = 0; i < READS; i += k) {
            uint32_t a = 0, b = 0, c = 0, d = 0, e = 0, f = 0, g = 0, h = 0;
            const char *p0 = AT(i), *p1 = AT(i + 1), *p2 = AT(i + 2), *p3 = AT(i + 3);
            const char *p4 = AT(i + 4), *p5 = AT(i + 5), *p6 = AT(i + 6), *p7 = AT(i + 7);
            LW(a, p0);
            if (k >= 2) LW(b, p1);
            if (k >= 4) { LW(c, p2); LW(d, p3); }
            if (k >= 8) { LW(e, p4); LW(f, p5); LW(g, p6); LW(h, p7); }
            sum += a + b + c + d + e + f + g + h;
        }
    }
    t = now() - t;
    sink = sum;
    return t / READS;
}

static void region(const char *name, const char *base, uint32_t bytes) {
    static const char *const ways[] = {"dep", "x0", "reg"};
    for (int way = 0; way < 3; way++)
        for (unsigned k = 1; k <= 8; k *= 2) {
            if (way == 0 && k > 1) break;
            double best = 1e30;
            for (int r = 0; r < 3; r++) {
                double t = run(base, bytes / LINE, way, k);
                if (t < best) best = t;
            }
            printf("MLP %s %s %u %.0f\n", name, ways[way], k, best);
        }
}

int main(void) {
    char *m = mmap(0, 3 * HUGE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    char *h = mmap(0, HUGE, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS | MAP_HUGETLB, -1, 0);
    if (m == MAP_FAILED) { perror("mmap"); return 1; }
    m = (char *)(((uintptr_t)m + HUGE - 1) & ~(uintptr_t)(HUGE - 1));
    memset(m, 0, HUGE);
    region("64K", m, 64u << 10);
    region("2M", m, HUGE);
    if (h == MAP_FAILED) { perror("MLP huge page"); return 1; }
    memset(h, 0, HUGE);
    region("2M-hp", h, HUGE);
    return 0;
}
