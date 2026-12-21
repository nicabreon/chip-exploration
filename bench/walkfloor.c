// SPDX-License-Identifier: Apache-2.0
// Where does the time of a short batch go? Diagnostic for the board's walker
// (as root, huge pages as for sweep.c, whose table and queries it uses): a
// batch of 2048 GETs taken apart into the walker's own part and the CPU's.
//   total   as in sweep.c at first: the CPU reads and adds the values up as they
//           come, and looks for new ones inside that loop
//   engine  the walker alone: the CPU waits in a loop without memory accesses
//           and looks at the busy register every 2 us or so
//   poll    the same, but looking all the time
//   cold    then the CPU reads and adds the values (not in its cache)
//   warm    and once more (now in its cache)
//   evict   engine, with the query arrays pushed out of the CPU's cache before
//   onearr  engine, with one array as keys and as bucket numbers (rows, empty)
//   chunk   total, with the check for new values outside the loop over them
//   half    chunk, but the CPU starts when half of the values are there: it
//           never waits, and its reads still meet the walker's
//   ahead   chunk, and a value line is prefetched two lines ahead
// "mmio" is the time of one read of a walker register.
// for three jobs: rows (sums of random 64-byte rows of 1 MiB), hash (544 KiB,
// 3.2 nodes for each GET) and empty (every bucket is empty: one short DRAM
// read, no node). Every sum is checked.
// Prints "WF job part ns ns ..." and "WI job reads_in_flight_x100 ..." (the
// meter's average during "engine", over all masters).
// Argument: repetitions (default 20).
#define main sweep_main
#include "sweep.c"
#undef main
#define REPS 64
enum { TOTAL, ENGINE, POLL, COLD, WARM, EVICT, ONEARR, CHUNK, HALF, AHEAD, PARTS };
static const char *const part[] = {"total", "engine", "poll", "cold", "warm", "evict", "onearr", "chunk", "half", "ahead"};
static long long tm[PARTS][REPS];
static uint8_t other[1 << 20];

static uint32_t fold(void) {
    uint32_t acc = 0;
    for (uint32_t q = 0; q < Q; q++) acc += rotl(((volatile uint32_t *)qval)[q], q & 31);
    return acc;
}
static long long engine(const uint32_t *keys, uint32_t spin) {
    w[0] = WADDR(bucket);
    w[1] = WADDR(node);
    w[2] = (sh + 2) | (0u << 8) | (1u << 12) | (2u << 16) | rows << 20;
    __asm__ volatile("fence" ::: "memory");
    w[0x58 / 4] = 0;                   // the meter starts
    long long t = now();
    *(volatile uint64_t *)&w[0x80 / 4] = (uint64_t)WADDR(qb) << 32 | WADDR(keys);
    *(volatile uint64_t *)&w[0x88 / 4] = (uint64_t)Q << 32 | WADDR(qval);
    while (w[0x94 / 4]) for (uint32_t i = 0; i < spin; i++) __asm__ volatile("nop");
    t = now() - t;
    __asm__ volatile("fence" ::: "memory");
    return t;
}
static uint32_t by_one(void) {
    uint32_t acc = 0;
    w[0] = WADDR(bucket);
    w[1] = WADDR(node);
    w[2] = (sh + 2) | (0u << 8) | (1u << 12) | (2u << 16) | rows << 20;
    __asm__ volatile("fence" ::: "memory");
    *(volatile uint64_t *)&w[0x80 / 4] = (uint64_t)WADDR(qb) << 32 | WADDR(qkey);
    *(volatile uint64_t *)&w[0x88 / 4] = (uint64_t)Q << 32 | WADDR(qval);
    for (uint32_t q = 0, ready = 0; q < Q; q++) {
        while (q >= ready) { ready = w[0x90 / 4]; __asm__ volatile("fence" ::: "memory"); }
        acc += rotl(qval[q], q & 31);
    }
    while (w[0x94 / 4]) ;
    return acc;
}
static uint32_t start_and_read(int p) {
    w[0] = WADDR(bucket);
    w[1] = WADDR(node);
    w[2] = (sh + 2) | (0u << 8) | (1u << 12) | (2u << 16) | rows << 20;
    __asm__ volatile("fence" ::: "memory");
    *(volatile uint64_t *)&w[0x80 / 4] = (uint64_t)WADDR(qb) << 32 | WADDR(qkey);
    *(volatile uint64_t *)&w[0x88 / 4] = (uint64_t)Q << 32 | WADDR(qval);
    uint32_t acc = 0, q = 0, n = Q, ready;
    if (p == HALF) while (w[0x90 / 4] < n / 2) ;
    while (q < n) {
        ready = w[0x90 / 4];
        __asm__ volatile("fence" ::: "memory");
        const uint32_t *v = qval;
        while (q < ready) {
            if (p == AHEAD && (q & 15) == 0 && q + 32 < ready) PF(&v[q + 32]);
            acc += rotl(v[q], q & 31);
            q++;
        }
    }
    while (w[0x94 / 4]) ;
    return acc;
}
static uint32_t meter(void) {
    uint32_t c = w[0x48 / 4], s = w[0x50 / 4];
    return c ? (uint32_t)((uint64_t)s * 100 / c) : 0;
}

int main(int argc, char **argv) {
    uint32_t reps = argc > 1 ? (uint32_t)atoi(argv[1]) : 20, wrong = 0, inflight[REPS];
    if (reps < 1 || reps > REPS) return 2;
    map();
    memset(other, 1, sizeof other);
    Q = QMAX;
    K = 16384;
    qkey = mem + npages * (HP / 4) - 3 * QMAX;
    qb = qkey + QMAX;
    qval = qb + QMAX;
    for (int job = 0; job < 3; job++) {
        static const char *const name[] = {"rows", "hash", "empty"};
        rows = job == 0;
        sh = rows ? 4 : 3;
        B = rows ? 0 : 8192;
        bucket = mem;
        node = mem + B;
        table_bytes = B * 4 + (K << (sh + 2));
        for (uint32_t r = 0; r < reps; r++) {
            if (rows) { build_rows(r); row_queries(0); } else { build(r); queries(1); }
            if (job == 2) memset(bucket, 0, B * 4);
            hand();
            uint32_t want = (rows ? sum0() : plain()) ^ probes;     // the values only
            for (uint32_t i = 0; i < PARTS; i++) {
                uint32_t p = i, got;
                if (i == COLD || i == WARM) continue;               // measured after "engine"
                if (p == ONEARR && job == 1) continue;
                memset(qval, 0xee, Q * 4);
                // the queries were written just before, as in sweep.c
                for (uint32_t q = 0; q < Q; q++) { ((volatile uint32_t *)qkey)[q] = qkey[q]; ((volatile uint32_t *)qb)[q] = qb[q]; }
                if (p == EVICT) for (uint32_t k = 0; k < 2; k++) for (uint32_t j = 0; j < sizeof other; j += 64) (void)*(volatile uint8_t *)&other[j];
                if (p >= CHUNK) {
                    long long t = now();
                    got = start_and_read(p);
                    tm[p][r] = now() - t;
                } else if (p == TOTAL) {
                    long long t = now();
                    got = by_one();
                    tm[p][r] = now() - t;
                } else {
                    tm[p][r] = engine(p == ONEARR ? qb : qkey, p == POLL ? 0 : 50);
                    if (p == ENGINE) inflight[r] = meter();
                    long long t = now();
                    got = fold();
                    if (p == ENGINE) {
                        tm[COLD][r] = now() - t;
                        t = now();
                        wrong += fold() != want;
                        tm[WARM][r] = now() - t;
                    }
                }
                if (got != want) {
                    wrong++;
                    printf("WB %s %s repetition %u: %08x, software %08x\n", name[job], part[p], r, got, want);
                }
            }
        }
        for (uint32_t p = 0; p < PARTS; p++) {
            if (p == ONEARR && job == 1) continue;
            printf("WF %s %s", name[job], part[p]);
            for (uint32_t r = 0; r < reps; r++) printf(" %lld", tm[p][r]);
            puts("");
        }
        printf("WI %s", name[job]);
        for (uint32_t r = 0; r < reps; r++) printf(" %u", inflight[r]);
        puts("");
        fflush(stdout);
    }
    long long t = now();
    for (int i = 0; i < 2048; i++) (void)w[0x90 / 4];
    printf("WF bus mmio %lld\n", now() - t);
    printf("WE %u wrong\n", wrong);
    return wrong != 0;
}
