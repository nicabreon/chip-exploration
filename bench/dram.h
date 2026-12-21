// SPDX-License-Identifier: Apache-2.0
// Shared by the DRAM programs of docs/structured-memory.md (chase, embed,
// hashget). Before including it, a program defines DRAM_WORDS, the 32-bit
// words of DRAM it uses.
// - DRAMP: the DRAM area, at 0x80000000 on the RV32 core (cached by
//   rtl/ref/dcache.v), a static array on the host.
// - mark(): the measured region starts here (a store to 0x10004, which
//   tb/tb_rv32_dram.v watches).
// - PF(p): with -DPREFETCH on the RV32 core, a prefetch hint for the line of
//   p: a load from p | 0x40000000, which the cache takes as "fetch this line,
//   do not wait" (system S0+). Nothing otherwise and on the host.
// - W_*: the registers of the walker beside the DRAM controller (system
//   S1), on the RV32 core only.
#include "common.h"

#ifdef HOST
static uint32_t dram_mem[DRAM_WORDS];
#define DRAMP dram_mem
static void mark(void) {}
#define PF(p) ((void)(p))
#elif defined(LINUX)
// a user process on the board's Linux: the area is ordinary (virtual) memory,
// line-aligned; the region is timed with the monotonic clock and the perf
// counters (common.h). Rocket's rv64imafdc has no prefetch instruction
// (no Zicbop; __builtin_prefetch emits nothing), so PF is a plain load into
// x0: nothing waits for its result, so a non-blocking data cache can fetch
// the line while the core goes on.
// With -DHUGEPAGES the area is one 2 MiB huge page (hugetlbfs; needs
// /proc/sys/vm/nr_hugepages), so one TLB entry covers it: no page walks.
#ifdef HUGEPAGES
#include <stdlib.h>
#include <sys/mman.h>
static uint32_t *dram_mem;
__attribute__((constructor(199))) static void dram_map(void) {
    _Static_assert(DRAM_WORDS * 4u <= 2u << 20, "more than one huge page");
    void *p = mmap(0, 2u << 20, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS | MAP_HUGETLB, -1, 0);
    if (p == MAP_FAILED) { perror("huge page"); exit(1); }
    dram_mem = p;
}
#else
static uint32_t dram_mem[DRAM_WORDS] __attribute__((aligned(64)));
#endif
#define DRAMP dram_mem
#ifdef WALK
// The walker in the board's SoC (tools/soc_nexys_walker.py), reached through
// /dev/mem as root. It reads DRAM by physical address, so the table must be
// contiguous: one huge page, whose address /proc/self/pagemap gives.
#ifndef HUGEPAGES
#error "WALK under Linux needs HUGEPAGES"
#endif
#include <fcntl.h>
#define WALK_PHYS 0x13000000
static volatile uint32_t *wreg;
static uint32_t walk_phys;
static long long walk_push;
#define WREG(o) wreg[(o) >> 2]
#define W_ADDR(p) (walk_phys + (uint32_t)((char *)(p) - (char *)dram_mem))
// Rocket has no user instruction that writes the data cache back; the walker's
// own command does it (rtl/board/walk_clean.v): it watches from walk_open(),
// before the table is built, which lines the cache may hold, and writes back
// those of the table. Done before the measured region: it is the cost of
// building the table, not of a GET. Its time is printed.
__attribute__((constructor(200))) static void walk_open(void) {
    uint64_t e = 0;
    dram_mem[0] = 0;                   // the page must be there
    int f = open("/proc/self/pagemap", O_RDONLY);
    if (f < 0 || pread(f, &e, 8, (off_t)((uintptr_t)dram_mem / 4096 * 8)) != 8 ||
        !(e >> 63) || !(e & ((1ull << 55) - 1))) {
        fprintf(stderr, "no physical address (root needed)\n");
        exit(1);
    }
    close(f);
    uint64_t pa = (e & ((1ull << 55) - 1)) << 12;
    f = open("/dev/mem", O_RDWR | O_SYNC);
    void *m = f < 0 ? MAP_FAILED : mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, f, WALK_PHYS);
    if (m == MAP_FAILED || (pa & 0x1fffff) || pa + (2u << 20) > 0x100000000ull) {
        fprintf(stderr, "walker not reachable, table at %llx\n", (unsigned long long)pa);
        exit(1);
    }
    wreg = m;
    walk_phys = (uint32_t)pa;
    WREG(0xb0) = walk_phys;
}
static uint32_t walk_lines;
static void walk_setup(void) {
    struct timespec a, b;
    clock_gettime(CLOCK_MONOTONIC, &a);
    __asm__ volatile("fence" ::: "memory");
    *(volatile uint64_t *)&WREG(0xa0) = (uint64_t)((DRAM_WORDS + 15) / 16) << 32 | walk_phys;
    while (WREG(0xa8)) ;
    clock_gettime(CLOCK_MONOTONIC, &b);
    walk_lines = WREG(0xac);
    walk_push = (long long)(b.tv_sec - a.tv_sec) * 1000000000LL + (b.tv_nsec - a.tv_nsec);
}
#define CACHE_CLEAN() ((void)0)
// the meter (rtl/board/walker_litedram.v): DRAM reads in flight, walker + CPU
static uint64_t walk_c, walk_s;
static uint32_t walk_probes0;          // the walker counts on from run to run
static void walk_meter(void) {
    walk_c = WREG(0x48);
    walk_c |= (uint64_t)WREG(0x4c) << 32;
    walk_s = WREG(0x50);
    walk_s |= (uint64_t)WREG(0x54) << 32;
}
static void walk_report(void) {
    fprintf(stderr, "WALK table %08x, handed over in %lld ns (%u of %u lines read), meter: %llu cycles, reads in flight x100 %llu\n",
            (unsigned)walk_phys, walk_push, (unsigned)walk_lines, (unsigned)((DRAM_WORDS + 15) / 16), (unsigned long long)walk_c,
            (unsigned long long)(walk_c ? walk_s * 100 / walk_c : 0));
}
#define WALK_METER() walk_meter()
#endif
static void mark(void) {
#ifdef WALK
    walk_setup();
    walk_probes0 = WREG(0x28);
    atexit(walk_report);
#endif
    perf_start();
    clock_gettime(CLOCK_MONOTONIC, &t_mark);
#ifdef WALK
    WREG(0x58) = 0;                    // the meter counts the region only
#endif
}
#ifdef PREFETCH
#define PF(p) __asm__ volatile("lw zero, 0(%0)" : : "r"(p) : "memory")
#else
#define PF(p) ((void)(p))
#endif
#else
#define DRAMP ((uint32_t *)0x80000000u)
static void mark(void) { *(volatile uint32_t *)0x00010004u = 1; }
#ifdef PREFETCH
#define PF(p) ((void)*(volatile uint32_t *)((uint32_t)(p) | 0x40000000u))
#else
#define PF(p) ((void)(p))
#endif
// registers of the walker (rtl/ref/walker.v, system S1)
#define WREG(o) (*(volatile uint32_t *)(0x00020000u + (o)))
#define W_ADDR(p) ((uint32_t)(p))
// write back every dirty line of the data cache, so that the walker, which
// reads DRAM directly, sees what the core wrote
#define CACHE_CLEAN() (*(volatile uint32_t *)0x00030000u = 1)
#endif
#ifndef HOST
#define W_BUCKETS WREG(0x00)
#define W_NODES WREG(0x04)
#define W_SHAPE WREG(0x08)
#define W_KEY WREG(0x10)
#define W_GO WREG(0x14)
#define W_RTAG WREG(0x20)
#define W_RVAL WREG(0x24)
#ifdef LINUX
#define W_PROBES (WREG(0x28) - walk_probes0)
// Rocket's register bus is 64 bits wide and LiteX turns any read on it, also
// a 32-bit one, into reads of both 32-bit registers of the pair. A read of
// 0x20 alone would thus also read 0x24, which removes the result. So take tag
// and value with one 64-bit read (low half first), and start a GET with one
// 64-bit write (key, then bucket number).
#define WREG64(o) (*(volatile uint64_t *)&wreg[(o) >> 2])
#define W_PUT(k, b) (WREG64(0x10) = (uint64_t)(b) << 32 | (k))
#ifdef BATCH
// one command for n GETs: arrays of keys, bucket numbers and values, line
// aligned, in the huge page after the table (the walker needs physical
// addresses); the walker reaches them through the CPU's coherent port
#define W_AT(i) ((uint32_t *)((char *)dram_mem + (1u << 20) + ((i) << 16)))
_Static_assert(DRAM_WORDS * 4u <= 1u << 20, "the arrays start 1 MiB into the page");
#define W_ARRAYS _Static_assert(Q <= 16384u, "64 KiB for each array");
#define qkey W_AT(0)
#define qb W_AT(1)
#define qval W_AT(2)
#define W_BATCH(k, b, v, n) do {                                            \
        __asm__ volatile("fence" ::: "memory");                             \
        WREG64(0x80) = (uint64_t)W_ADDR(b) << 32 | W_ADDR(k);               \
        WREG64(0x88) = (uint64_t)(n) << 32 | W_ADDR(v);                     \
    } while (0)
static inline uint32_t w_batch_done(void) {
    uint32_t d = WREG(0x90);
    __asm__ volatile("fence" ::: "memory");    // the values after the count
    return d;
}
#define W_BATCH_DONE() w_batch_done()
#endif
#define W_TAKE(tag, val) do { uint64_t r_ = WREG64(0x20); (tag) = (uint32_t)r_; (val) = (uint32_t)(r_ >> 32); } while (0)
#else
#define W_PROBES WREG(0x28)
#define W_PUT(k, b) do { W_KEY = (k); W_GO = (b); } while (0)
#define W_TAKE(tag, val) do { (tag) = W_RTAG; (val) = W_RVAL; } while (0)
#endif
#endif
#ifndef WALK_METER
#define WALK_METER() ((void)0)
#endif
