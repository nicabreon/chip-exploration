// SPDX-License-Identifier: Apache-2.0
// When does the walker win, and when not? The hash-table GETs of
// bench/hashget.c over a range of table sizes, chain lengths, key patterns
// and batch sizes, on the board's Linux (as root; huge pages, see below).
// All methods run in one process on the same table and the same queries:
//   plain           one GET after the other
//   pf2 pf4 pf8     the prefetching loop of hashget.c, 2, 4 or 8 GETs ahead
//   amac            8 GETs interleaved (AMAC)
//   walk            the walker's batch command (rtl/board/walk_batch.v)
//   hand            handing the table to the walker first (walk_clean.v)
// Each repetition builds the table again with other values, hands it over,
// lets the walker answer, then runs the software methods, which so find the
// caches as warm as the GETs before left them. Every method must give the
// same checksum: a stale or wrong value shows.
// Usage: sweep [repetitions, default 12] [groups, default skcb]
//   s table size, skewed keys    k table size, uniform keys
//   c chain length               b GETs in a batch
// Prints for each point
//   SW group dist nodes buckets gets table_bytes probes checksum
// (nodes compared and checksum of the first repetition) and then one line
//   SN method ns ns ...
// for each method. Tables above 2 MiB need huge pages that lie one after the
// other in DRAM; points for which there are not enough are left out ("SX").
// walk_clean watches 16 MiB from the first one (2 MiB before 2026-12-21: there
// "hand" read every line of the rest).
// With -DHOST: no walker, one repetition: the checksums to compare with.
#define _GNU_SOURCE                    // mremap
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#define HP (2u << 20)
#define PAGES 5u                       // 10 MiB at most
#define QMAX 2048u
#define G 8u
static uint32_t rng;
static uint32_t xs(void) { rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5; return rng; }
static inline uint32_t rotl(uint32_t x, int k) { return (x << k) | (x >> ((32 - k) & 31)); }
static uint32_t ha(uint32_t x) { x ^= x >> 16; x += x << 3; x ^= x >> 11; x += x << 15; x ^= x >> 7; return x; }
static uint32_t hb(uint32_t x) { x += x << 10; x ^= x >> 6; x += x << 3; x ^= x >> 11; x += x << 15; return x; }
static uint32_t keyof(uint32_t k) { return ha(k + 0x9e3779b9u); }

static uint32_t *mem;                  // the table, then qkey, qb, qval at the end
static uint32_t npages, bad;
static uint32_t *bucket, *node, *qkey, *qb, *qval;
#define KEY(n) node[((n) << 3) + 0]
#define VAL(n) node[((n) << 3) + 1]
#define NEXT(n) node[((n) << 3) + 2]

#ifdef HOST
#define PF(p) ((void)(p))
static void map(void) { npages = PAGES; mem = aligned_alloc(HP, (size_t)PAGES * HP); }
#else
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>
#define PF(p) __asm__ volatile("lw zero, 0(%0)" : : "r"(p) : "memory")
static volatile uint32_t *w;
static uint32_t pa;
#define WADDR(p) (pa + (uint32_t)((char *)(p) - (char *)mem))
// the longest run of huge pages that follow each other in DRAM, PAGES at
// most, moved to follow each other in our addresses too
static void map(void) {
    enum { TRY = 16 };
    char *v[TRY];
    uint64_t a[TRY];
    int n = 0, pm = open("/proc/self/pagemap", O_RDONLY), f = open("/dev/mem", O_RDWR | O_SYNC);
    for (; n < TRY; n++) {
        v[n] = mmap(0, HP, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_HUGETLB, -1, 0);
        if (v[n] == MAP_FAILED) break;
        v[n][0] = 0;
        uint64_t e = 0;
        if (pread(pm, &e, 8, (off_t)((uintptr_t)v[n] / 4096 * 8)) != 8 || !(e & ((1ull << 55) - 1))) { puts("no physical address"); exit(1); }
        a[n] = (e & ((1ull << 55) - 1)) << 12;
    }
    if (!n) { perror("huge page"); exit(1); }
    for (int i = 1; i < n; i++) for (int j = i; j && a[j] < a[j - 1]; j--) {
        uint64_t t = a[j]; a[j] = a[j - 1]; a[j - 1] = t;
        char *u = v[j]; v[j] = v[j - 1]; v[j - 1] = u;
    }
    int best = 0, len = 0;
    for (int i = 0, s = 0; i < n; i++) {
        if (i && a[i] != a[i - 1] + HP) s = i;
        if (i - s + 1 > len) { len = i - s + 1; best = s; }
    }
    if (len > (int)PAGES) len = PAGES;
    char *room = mmap(0, (size_t)(len + 1) * HP, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    room = (char *)(((uintptr_t)room + HP - 1) & ~(uintptr_t)(HP - 1));
    for (int i = 0; i < len; i++)
        if (mremap(v[best + i], HP, HP, MREMAP_MAYMOVE | MREMAP_FIXED, room + (size_t)i * HP) == MAP_FAILED) {
            if (i == 0) { perror("mremap"); exit(1); }
            len = i;
        }
    mem = (uint32_t *)room;
    pa = (uint32_t)a[best];
    npages = len;
    w = mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, f, 0x13000000);
    if ((void *)w == MAP_FAILED) { perror("walker"); exit(1); }
    w[0xb0 / 4] = pa;                  // watch from now on, before any table is built
    printf("SI %d huge pages, %u in a row at %08x\n", n, npages, pa);
}
#endif

static long long now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000000000LL + t.tv_nsec;
}

static uint32_t K, B, Q;
static void build(uint32_t rep) {
    rng = 0x12345678u + rep * 0x01000193u;
    memset(bucket, 0, B * 4);
    for (uint32_t k = 0; k < K; k++) {
        uint32_t key = keyof(k), b = hb(key) & (B - 1);
        KEY(k) = key;
        VAL(k) = xs();
        NEXT(k) = bucket[b];
        bucket[b] = k + 1;
    }
}
static void queries(int skew) {
    rng = 0x2545f491u;
    for (uint32_t q = 0; q < Q; q++) {
        uint32_t r = xs() & (K - 1);
        if (skew) r >>= xs() & 15;     // rank r with probability about 1/r
        qkey[q] = keyof(r);
        qb[q] = hb(qkey[q]) & (B - 1);
    }
}

static uint32_t probes;
static inline __attribute__((always_inline)) uint32_t loop(uint32_t dist) {
    uint32_t acc = 0, pr = 0;
    const uint32_t *const bk = bucket, *const nd = node, *const qk = qkey, *const qu = qb, n = Q;
    for (uint32_t q = 0; q < n; q++) {
        if (dist) {
            if (q + 2 * dist < n) PF(&bk[qu[q + 2 * dist]]);
            if (q + dist < n) {
                uint32_t h = *(const volatile uint32_t *)&bk[qu[q + dist]];
                if (h) PF(&nd[(h - 1) << 3]);
            }
        }
        uint32_t key = qk[q], p = bk[qu[q]];
        while (p) {
            const uint32_t *x = &nd[(p - 1) << 3];
            pr++;
            if (x[0] == key) { acc += rotl(x[1], q & 31); break; }
            p = x[2];
        }
    }
    probes = pr;
    return acc ^ pr;
}
static __attribute__((noinline)) uint32_t plain(void) { return loop(0); }
static __attribute__((noinline)) uint32_t pf2(void) { return loop(2); }
static __attribute__((noinline)) uint32_t pf4(void) { return loop(4); }
static __attribute__((noinline)) uint32_t pf8(void) { return loop(8); }
static __attribute__((noinline)) uint32_t amac(void) {
    const uint32_t *const bk = bucket, *const nd = node, *const qk = qkey, *const qu = qb, n = Q;
    uint32_t st[G], sk[G], sp[G], sq[G], next = 0, finished = 0, acc = 0, pr = 0;
    for (uint32_t g = 0; g < G; g++) {
        st[g] = 0;
        if (next < n) { sq[g] = next; sk[g] = qk[next]; sp[g] = qu[next]; PF(&bk[sp[g]]); st[g] = 1; next++; }
    }
    while (finished < n) for (uint32_t g = 0; g < G; g++) {
        uint32_t s = st[g], p;
        if (s == 0) continue;
        if (s == 1) p = bk[sp[g]];
        else {
            const uint32_t *x = &nd[sp[g] << 3];
            pr++;
            if (x[0] == sk[g]) { acc += rotl(x[1], sq[g] & 31); p = 0; } else p = x[2];
        }
        if (p) { sp[g] = p - 1; PF(&nd[(p - 1) << 3]); st[g] = 2; continue; }
        finished++;
        st[g] = 0;
        if (next < n) { sq[g] = next; sk[g] = qk[next]; sp[g] = qu[next]; PF(&bk[sp[g]]); st[g] = 1; next++; }
    }
    probes = pr;
    return acc ^ pr;
}
#ifndef HOST
static uint32_t table_bytes;
static uint32_t hand(void) {
    __asm__ volatile("fence" ::: "memory");
    *(volatile uint64_t *)&w[0xa0 / 4] = (uint64_t)((table_bytes + 63) / 64) << 32 | pa;
    while (w[0xa8 / 4]) ;
    return 0;
}
static uint32_t walk(void) {
    uint32_t acc = 0, p0 = w[0x28 / 4];
    w[0] = WADDR(bucket);
    w[1] = WADDR(node);
    w[2] = 5u | (0u << 8) | (1u << 12) | (2u << 16);
    __asm__ volatile("fence" ::: "memory");
    *(volatile uint64_t *)&w[0x80 / 4] = (uint64_t)WADDR(qb) << 32 | WADDR(qkey);
    *(volatile uint64_t *)&w[0x88 / 4] = (uint64_t)Q << 32 | WADDR(qval);
    for (uint32_t q = 0, ready = 0; q < Q; q++) {
        while (q >= ready) { ready = w[0x90 / 4]; __asm__ volatile("fence" ::: "memory"); }
        acc += rotl(qval[q], q & 31);
    }
    while (w[0x94 / 4]) ;              // the walker's registers are ours again
    probes = w[0x28 / 4] - p0;
    return acc ^ probes;
}
#endif

static const struct { const char *name; uint32_t (*f)(void); } M[] = {
#ifndef HOST
    {"hand", hand}, {"walk", walk},
#endif
    {"plain", plain}, {"pf2", pf2}, {"pf4", pf4}, {"pf8", pf8}, {"amac", amac}};
#define NM (sizeof M / sizeof M[0])
#define RMAX 64
static long long ns[NM][RMAX];

static void point(char group, int skew, uint32_t k, uint32_t b, uint32_t q, uint32_t reps) {
    K = k; B = b; Q = q;
    uint32_t nodes_at = (B * 4 + 63) & ~63u, bytes = nodes_at + K * 32;
    if (bytes + 3 * QMAX * 4 > npages * HP) { printf("SX %c %u %u %u\n", group, k, b, q); return; }
    bucket = mem;
    node = mem + nodes_at / 4;
    qkey = mem + npages * (HP / 4) - 3 * QMAX;
    qb = qkey + QMAX;
    qval = qb + QMAX;
#ifndef HOST
    table_bytes = bytes;
#endif
    queries(skew);
    uint32_t c0 = 0, p0 = 0;
    for (uint32_t r = 0; r < reps; r++) {
        build(r);
        uint32_t c[NM];
        for (uint32_t m = 0; m < NM; m++) {
            // the software methods take turns at being first
            uint32_t i = m;
            if (m + 5 >= NM) i = NM - 5 + (m - (NM - 5) + r) % 5;
            long long t = now();
            c[i] = M[i].f();
            ns[i][r] = now() - t;
        }
        if (r == 0) { c0 = c[NM - 1]; p0 = probes; }
        for (uint32_t m = NM > 5; m < NM; m++) if (c[m] != c[NM - 1]) {
            bad++;
            printf("SB %s repetition %u: %08x, amac %08x\n", M[m].name, r, c[m], c[NM - 1]);
        }
    }
    printf("SW %c %s %u %u %u %u %u %08x\n", group, skew ? "skewed" : "uniform", K, B, Q, bytes, p0, c0);
#ifndef HOST
    for (uint32_t m = 0; m < NM; m++) {
        printf("SN %s", M[m].name);
        for (uint32_t r = 0; r < reps; r++) printf(" %lld", ns[m][r]);
        puts("");
    }
#endif
    fflush(stdout);
}

int main(int argc, char **argv) {
#ifdef HOST
    uint32_t reps = 1;
#else
    uint32_t reps = argc > 1 ? (uint32_t)atoi(argv[1]) : 12;
    if (reps < 1 || reps > RMAX) return 2;
#endif
    const char *groups = argc > 2 ? argv[2] : "skcb";
    map();
    static const uint32_t size[] = {128, 512, 2048, 8192, 16384, 32768, 65536, 131072, 262144};
    for (int skew = 1; skew >= 0; skew--) if (strchr(groups, skew ? 's' : 'k'))
        for (uint32_t i = 0; i < sizeof size / sizeof size[0]; i++)
            point(skew ? 's' : 'k', skew, size[i], size[i] / 2, QMAX, reps);
    if (strchr(groups, 'c'))
        for (uint32_t b = 32768; b >= 512; b /= 2) point('c', 1, 16384, b, QMAX, reps);
    if (strchr(groups, 'b'))
        for (uint32_t q = 16; q <= QMAX; q *= 2) point('b', 1, 16384, 8192, q, reps);
    printf("SE %u wrong\n", bad);
    return bad != 0;
}
