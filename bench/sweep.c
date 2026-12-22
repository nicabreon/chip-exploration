// SPDX-License-Identifier: Apache-2.0
// When does the walker win, and when not? The hash-table GETs of
// bench/hashget.c over a range of table sizes, chain lengths, key patterns
// and batch sizes, on the board's Linux (as root; huge pages, see below).
// All methods run in one process on the same table and the same queries:
//   plain           one GET after the other
//   pf2 pf4 pf8     the prefetching loop of hashget.c, 2, 4 or 8 GETs ahead
//   amac            8 GETs interleaved (AMAC)
//   mix8            the same with less to do for each node: a slot always holds
//                   a node, the bucket is prefetched and read before
//                   (added 2026-12-21; not in the first two result files)
//   walk            the walker's batch command (rtl/board/walk_batch.v); the CPU
//                   asks how far it is once for all the values that are there
//   walkpf          the same, prefetching the values two lines ahead
//                   (result files before 2026-12-21 16:30 have one "walk" that
//                   asked in the loop over the values: slower, bench/walkfloor.c)
//   hand            handing the table to the walker first (walk_clean.v)
// Each repetition builds the table again with other values, hands it over,
// lets the walker answer, then runs the software methods, which so find the
// caches as warm as the GETs before left them. Every method must give the
// same checksum: a stale or wrong value shows.
// Usage: sweep [repetitions, default 12] [groups, default skcb]
//   s table size, skewed keys    k table size, uniform keys
//   c chain length               b GETs in a batch
// and two other kinds of work, only if named:
//   e f  embedding lookups as in bench/embed.c: a "GET" is the sum of the 16
//        words of one 64-byte row; table size, uniform (e) or skewed (f) rows.
//        Needs a walker that sums rows (rtl/ref/walker.v, SUM = 1). Software:
//        plain and prefetching 1, 2, 4 or 8 rows ahead (pf1 ...)
//   l m  lists as in bench/chase.c: 16384 (l) or 65536 (m) nodes of 64 bytes in
//        random order, cut into 1 to 1024 lists; a GET walks one list to its
//        last node. Software: plain, amac, and mix with 4, 8 or 16 slots
// Prints for each point
//   SW group dist nodes buckets gets table_bytes probes checksum
// (nodes compared and checksum of the first repetition) and then one line
//   SN method ns ns ...
// for each method. Tables above 2 MiB need huge pages that lie one after the
// other in DRAM; points for which there are not enough are left out ("SX").
// walk_clean watches 16 MiB from the first one (2 MiB before 2026-12-21: there
// "hand" read every line of the rest).
// With -DHOST: no walker, one repetition: the checksums to compare with.
// With -DBIG: tables of up to 272 MiB, far more than any cache (groups S K:
// GETs, skewed and uniform keys; E F: embedding rows, uniform and skewed), and
// 2^20 GETs a batch, so that one pass over the queries touches more than a PC's
// caches hold and the next method does not find its data there. More software
// methods: pf16, amac16, mix16, mix32; for rows pf16, pf32, pf64. "hand" reads
// every line beyond the 16 MiB watched.
// With -DHOST -DPC as well: the same software timed on a PC, with its
// prefetch instruction, in transparent huge pages; also mix64 and pf128.
#define _GNU_SOURCE                    // mremap
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#define HP (2u << 20)
#ifdef BIG
#define PAGES 143u                     // 286 MiB at most
#define TRY 200
#define QMAX (1u << 20)
#else
#define PAGES 5u                       // 10 MiB at most
#define TRY 16
#define QMAX 2048u
#endif
#ifdef PC
#define GMAX 64u
#else
#define GMAX 32u
#endif
static uint32_t rng;
static uint32_t xs(void) { rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5; return rng; }
static inline uint32_t rotl(uint32_t x, int k) { return (x << k) | (x >> ((32 - k) & 31)); }
static uint32_t ha(uint32_t x) { x ^= x >> 16; x += x << 3; x ^= x >> 11; x += x << 15; x ^= x >> 7; return x; }
static uint32_t hb(uint32_t x) { x += x << 10; x ^= x >> 6; x += x << 3; x ^= x >> 11; x += x << 15; return x; }
static uint32_t keyof(uint32_t k) { return ha(k + 0x9e3779b9u); }

static uint32_t *mem;                  // the table, then qkey, qb, qval at the end
static uint32_t npages, bad;
static uint32_t *bucket, *node, *qkey, *qb, *qval;
static uint32_t sh;                    // log2(words of a node)
#define KEY(n) node[((n) << sh) + 0]
#define VAL(n) node[((n) << sh) + 1]
#define NEXT(n) node[((n) << sh) + 2]

#ifdef HOST
#ifdef PC
#include <sys/mman.h>
#define PF(p) __builtin_prefetch(p)
#else
#define PF(p) ((void)(p))
#endif
static void map(void) {
    npages = PAGES;
    mem = aligned_alloc(HP, (size_t)PAGES * HP);
#ifdef PC
    if (madvise(mem, (size_t)PAGES * HP, MADV_HUGEPAGE)) perror("huge pages");
#endif
}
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

// ---- embedding rows
static void build_rows(uint32_t rep) {
    rng = 0x12345678u + rep * 0x01000193u;
    for (uint32_t i = 0; i < K * 16; i++) node[i] = xs();
}
static void row_queries(int skew) {
    rng = 0x2545f491u;
    for (uint32_t q = 0; q < Q; q++) {
        uint32_t r = xs() & (K - 1);
        if (skew) r = ha(r >> (xs() & 15)) & (K - 1);      // popular rows lie anywhere
        qkey[q] = 0;
        qb[q] = r;
    }
}
// ---- lists: B of them, K / B nodes each
static void build_lists(uint32_t rep) {
    static uint32_t perm[65536];
    rng = 0x12345678u + rep * 0x01000193u;
    for (uint32_t i = 0; i < K; i++) perm[i] = i;
    for (uint32_t i = K - 1; i > 0; i--) {
        uint32_t j = (uint32_t)((uint64_t)xs() * (i + 1) >> 32), t = perm[i];
        perm[i] = perm[j];
        perm[j] = t;
    }
    uint32_t len = K / B;
    for (uint32_t i = 0; i < K; i++) {
        uint32_t n = perm[i];
        KEY(n) = keyof(n);
        VAL(n) = xs();
        NEXT(n) = i % len == len - 1 ? 0 : perm[i + 1] + 1;
    }
    for (uint32_t b = 0; b < B; b++) {
        bucket[b] = perm[b * len] + 1;
        qkey[b] = keyof(perm[b * len + len - 1]);
        qb[b] = b;
    }
}

static uint32_t probes;
static inline __attribute__((always_inline)) uint32_t sums(uint32_t dist) {
    const uint32_t *const nd = node, *const qu = qb, n = Q;
    uint32_t acc = 0;
    for (uint32_t q = 0; q < n; q++) {
        if (dist && q + dist < n) PF(&nd[qu[q + dist] << 4]);
        const uint32_t *x = &nd[qu[q] << 4];
        acc += rotl(x[0] + x[1] + x[2] + x[3] + x[4] + x[5] + x[6] + x[7] + x[8] + x[9] + x[10] + x[11] + x[12] + x[13] + x[14] + x[15], q & 31);
    }
    probes = 0;
    return acc;
}
static __attribute__((noinline)) uint32_t sum0(void) { return sums(0); }
static __attribute__((noinline)) uint32_t sum1(void) { return sums(1); }
static __attribute__((noinline)) uint32_t sum2(void) { return sums(2); }
static __attribute__((noinline)) uint32_t sum4(void) { return sums(4); }
static __attribute__((noinline)) uint32_t sum8(void) { return sums(8); }
static __attribute__((noinline)) uint32_t sum16(void) { return sums(16); }
static __attribute__((noinline)) uint32_t sum32(void) { return sums(32); }
static __attribute__((noinline)) uint32_t sum64(void) { return sums(64); }
static inline __attribute__((always_inline)) uint32_t loop(uint32_t dist, uint32_t s) {
    uint32_t acc = 0, pr = 0;
    const uint32_t *const bk = bucket, *const nd = node, *const qk = qkey, *const qu = qb, n = Q;
    for (uint32_t q = 0; q < n; q++) {
        if (dist) {
            if (q + 2 * dist < n) PF(&bk[qu[q + 2 * dist]]);
            if (q + dist < n) {
                uint32_t h = *(const volatile uint32_t *)&bk[qu[q + dist]];
                if (h) PF(&nd[(h - 1) << s]);
            }
        }
        uint32_t key = qk[q], p = bk[qu[q]];
        while (p) {
            const uint32_t *x = &nd[(p - 1) << s];
            pr++;
            if (x[0] == key) { acc += rotl(x[1], q & 31); break; }
            p = x[2];
        }
    }
    probes = pr;
    return acc ^ pr;
}
static __attribute__((noinline)) uint32_t plain(void) { return loop(0, 3); }
static __attribute__((noinline)) uint32_t pf2(void) { return loop(2, 3); }
static __attribute__((noinline)) uint32_t pf4(void) { return loop(4, 3); }
static __attribute__((noinline)) uint32_t pf8(void) { return loop(8, 3); }
static __attribute__((noinline)) uint32_t pf16(void) { return loop(16, 3); }
static __attribute__((noinline)) uint32_t list(void) { return loop(0, 4); }
static inline __attribute__((always_inline)) uint32_t slots(uint32_t G, uint32_t nsh) {
    const uint32_t *const bk = bucket, *const nd = node, *const qk = qkey, *const qu = qb, n = Q;
    uint32_t st[GMAX], sk[GMAX], sp[GMAX], sq[GMAX], next = 0, finished = 0, acc = 0, pr = 0;
    for (uint32_t g = 0; g < G; g++) {
        st[g] = 0;
        if (next < n) { sq[g] = next; sk[g] = qk[next]; sp[g] = qu[next]; PF(&bk[sp[g]]); st[g] = 1; next++; }
    }
    while (finished < n) for (uint32_t g = 0; g < G; g++) {
        uint32_t s = st[g], p;
        if (s == 0) continue;
        if (s == 1) p = bk[sp[g]];
        else {
            const uint32_t *x = &nd[sp[g] << nsh];
            pr++;
            if (x[0] == sk[g]) { acc += rotl(x[1], sq[g] & 31); p = 0; } else p = x[2];
        }
        if (p) { sp[g] = p - 1; PF(&nd[(p - 1) << nsh]); st[g] = 2; continue; }
        finished++;
        st[g] = 0;
        if (next < n) { sq[g] = next; sk[g] = qk[next]; sp[g] = qu[next]; PF(&bk[sp[g]]); st[g] = 1; next++; }
    }
    probes = pr;
    return acc ^ pr;
}
static __attribute__((noinline)) uint32_t amac(void) { return slots(8, 3); }
static __attribute__((noinline)) uint32_t amac16(void) { return slots(16, 3); }
static __attribute__((noinline)) uint32_t list8(void) { return slots(8, 4); }
static inline __attribute__((always_inline)) uint32_t mix(uint32_t G, uint32_t nsh) {
    const uint32_t *const bk = bucket, *const nd = node, *const qk = qkey, *const qu = qb, n = Q;
    const uint32_t *x[GMAX], *y;       // a slot: its node, key and number
    uint32_t k[GMAX], id[GMAX], next = 0, live = 0, acc = 0, pr = 0, p, q;
// the next GET whose bucket is not empty goes into slot s; 0 if there is none
#define FILL(s) ({                                                          \
        uint32_t ok = 0;                                                    \
        while (next < n && !ok) {                                           \
            q = next++;                                                     \
            p = bk[qu[q]];                                                  \
            if (q + G < n) PF(&bk[qu[q + G]]);                              \
            if (p) {                                                        \
                y = &nd[(p - 1) << nsh];                                    \
                PF(y);                                                      \
                x[s] = y; k[s] = qk[q]; id[s] = q; ok = 1;                  \
            }                                                               \
        }                                                                   \
        ok; })
    for (q = 0; q < G && q < n; q++) PF(&bk[qu[q]]);
    while (live < G && FILL(live)) live++;
    while (live) for (uint32_t g = 0; g < live;) {
        y = x[g];
        p = y[2];
        pr++;
        if (y[0] == k[g]) { acc += rotl(y[1], id[g] & 31); p = 0; }
        if (p) {
            y = &nd[(p - 1) << nsh];
            PF(y);
            x[g++] = y;
        } else if (FILL(g)) g++;
        else { live--; x[g] = x[live]; k[g] = k[live]; id[g] = id[live]; }     // one slot less
    }
    probes = pr;
    return acc ^ pr;
}
static __attribute__((noinline)) uint32_t mix8(void) { return mix(8, 3); }
static __attribute__((noinline)) uint32_t mix16(void) { return mix(16, 3); }
static __attribute__((noinline)) uint32_t mix32(void) { return mix(32, 3); }
#ifdef PC
static __attribute__((noinline)) uint32_t mix64(void) { return mix(64, 3); }
static __attribute__((noinline)) uint32_t sum128(void) { return sums(128); }
#endif
static __attribute__((noinline)) uint32_t lmix4(void) { return mix(4, 4); }
static __attribute__((noinline)) uint32_t lmix8(void) { return mix(8, 4); }
static __attribute__((noinline)) uint32_t lmix16(void) { return mix(16, 4); }
#ifndef HOST
static uint32_t table_bytes, rows;
static uint32_t hand(void) {
    __asm__ volatile("fence" ::: "memory");
    *(volatile uint64_t *)&w[0xa0 / 4] = (uint64_t)((table_bytes + 63) / 64) << 32 | pa;
    while (w[0xa8 / 4]) ;
    return 0;
}
static inline __attribute__((always_inline)) uint32_t batch(int ahead) {
    uint32_t acc = 0, p0 = w[0x28 / 4];
    w[0] = WADDR(bucket);
    w[1] = WADDR(node);
    w[2] = (sh + 2) | (0u << 8) | (1u << 12) | (2u << 16) | rows << 20;
    __asm__ volatile("fence" ::: "memory");
    *(volatile uint64_t *)&w[0x80 / 4] = (uint64_t)WADDR(qb) << 32 | WADDR(qkey);
    *(volatile uint64_t *)&w[0x88 / 4] = (uint64_t)Q << 32 | WADDR(qval);
    const uint32_t *const v = qval, n = Q;
    for (uint32_t q = 0; q < n;) {
        uint32_t ready = w[0x90 / 4];
        __asm__ volatile("fence" ::: "memory");
        for (; q < ready; q++) {
            if (ahead && (q & 15) == 0 && q + 32 < ready) PF(&v[q + 32]);
            acc += rotl(v[q], q & 31);
        }
    }
    while (w[0x94 / 4]) ;              // the walker's registers are ours again
    probes = w[0x28 / 4] - p0;
    return acc ^ probes;
}
static __attribute__((noinline)) uint32_t walk(void) { return batch(0); }
static __attribute__((noinline)) uint32_t walkpf(void) { return batch(1); }
#endif

struct method { const char *name; uint32_t (*f)(void); };
#ifndef HOST
#define WALKER {"hand", hand}, {"walk", walk}, {"walkpf", walkpf},
#define WM 3u                          // the walker's methods, which come first
#else
#define WALKER
#define WM 0u
#endif
#ifdef PC
#define PCGETS , {"mix64", mix64}
#define PCROWS , {"pf128", sum128}
#else
#define PCGETS
#define PCROWS
#endif
#ifdef BIG
#define MOREGETS , {"pf16", pf16}, {"amac16", amac16}, {"mix16", mix16}, {"mix32", mix32} PCGETS
#define MOREROWS , {"pf16", sum16}, {"pf32", sum32}, {"pf64", sum64} PCROWS
#else
#define MOREGETS
#define MOREROWS
#endif
static const struct method GETS[] = {WALKER {"plain", plain}, {"pf2", pf2}, {"pf4", pf4}, {"pf8", pf8}, {"amac", amac}, {"mix8", mix8} MOREGETS},
    ROWS[] = {WALKER {"plain", sum0}, {"pf1", sum1}, {"pf2", sum2}, {"pf4", sum4}, {"pf8", sum8} MOREROWS},
    LISTS[] = {WALKER {"plain", list}, {"amac", list8}, {"mix4", lmix4}, {"mix8", lmix8}, {"mix16", lmix16}};
#define NMAX (sizeof GETS / sizeof GETS[0])
#define RMAX 64
static long long ns[NMAX][RMAX];

static void point(char group, int skew, uint32_t k, uint32_t b, uint32_t q, uint32_t reps) {
    int emb = strchr("efEF", group) != 0, lst = strchr("lm", group) != 0;
    const struct method *M = emb ? ROWS : lst ? LISTS : GETS;
    uint32_t NM = (emb ? sizeof ROWS : lst ? sizeof LISTS : sizeof GETS) / sizeof GETS[0], NS = NM - WM;
    K = k; B = b; Q = q;
    sh = emb || lst ? 4 : 3;
    uint32_t nodes_at = (B * 4 + 63) & ~63u, bytes = nodes_at + (K << (sh + 2));
    if (bytes + 3 * QMAX * 4 > npages * HP) { printf("SX %c %u %u %u\n", group, k, b, q); return; }
    bucket = mem;
    node = mem + nodes_at / 4;
    qkey = mem + npages * (HP / 4) - 3 * QMAX;
    qb = qkey + QMAX;
    qval = qb + QMAX;
#ifndef HOST
    table_bytes = bytes;
    rows = emb;
#endif
    if (emb) row_queries(skew); else if (!lst) queries(skew);
    uint32_t c0 = 0, p0 = 0;
    for (uint32_t r = 0; r < reps; r++) {
        if (emb) build_rows(r); else if (lst) build_lists(r); else build(r);
        uint32_t c[NMAX];
        for (uint32_t m = 0; m < NM; m++) {
            // the two ways of the walker, and the software methods, take turns at being first
            uint32_t i = m;
            if (m > 0 && m < WM) i = 1 + (m - 1 + r) % (WM - 1);
            if (m >= WM) i = WM + (m - WM + r) % NS;
            long long t = now();
            c[i] = M[i].f();
            ns[i][r] = now() - t;
        }
        if (r == 0) { c0 = c[NM - 1]; p0 = probes; }
        for (uint32_t m = WM > 0; m < NM; m++) if (c[m] != c[NM - 1]) {
            bad++;
            printf("SB %s repetition %u: %08x, %s %08x\n", M[m].name, r, c[m], M[NM - 1].name, c[NM - 1]);
        }
    }
    printf("SW %c %s %u %u %u %u %u %08x\n", group, skew ? "skewed" : "uniform", K, B, Q, bytes, p0, c0);
#if !defined HOST || defined PC
    for (uint32_t m = 0; m < NM; m++) {
        printf("SN %s", M[m].name);
        for (uint32_t r = 0; r < reps; r++) printf(" %lld", ns[m][r]);
        puts("");
    }
#endif
    fflush(stdout);
}

int main(int argc, char **argv) {
#if defined HOST && !defined PC
    uint32_t reps = 1;
#else
    uint32_t reps = argc > 1 ? (uint32_t)atoi(argv[1]) : 12;
    if (reps < 1 || reps > RMAX) return 2;
#endif
#ifdef BIG
    const char *groups = argc > 2 ? argv[2] : "SKEF";
#elif defined HOST
    const char *groups = argc > 2 ? argv[2] : "skcbeflm";
#else
    const char *groups = argc > 2 ? argv[2] : "skcb";
#endif
    map();
#ifdef BIG
    for (const char *g = groups; *g; g++) {
        if (strchr("SK", *g)) for (uint32_t k = 1u << 20; k <= 1u << 23; k <<= 3) point(*g, *g == 'S', k, k / 2, QMAX, reps);
        if (strchr("EF", *g)) for (uint32_t k = 1u << 19; k <= 1u << 22; k <<= 3) point(*g, *g == 'F', k, 0, QMAX, reps);
    }
#endif
    static const uint32_t size[] = {128, 512, 2048, 8192, 16384, 32768, 65536, 131072, 262144};
    for (int skew = 1; skew >= 0; skew--) if (strchr(groups, skew ? 's' : 'k'))
        for (uint32_t i = 0; i < sizeof size / sizeof size[0]; i++)
            point(skew ? 's' : 'k', skew, size[i], size[i] / 2, QMAX, reps);
    if (strchr(groups, 'c'))
        for (uint32_t b = 32768; b >= 512; b /= 2) point('c', 1, 16384, b, QMAX, reps);
    if (strchr(groups, 'b'))
        for (uint32_t q = 16; q <= QMAX; q *= 2) point('b', 1, 16384, 8192, q, reps);
    for (int skew = 0; skew < 2; skew++) if (strchr(groups, skew ? 'f' : 'e'))
        for (uint32_t k = 256; k <= 131072; k *= k < 4096 ? 4 : 2) point(skew ? 'f' : 'e', skew, k, 0, QMAX, reps);
    for (int big = 0; big < 2; big++) if (strchr(groups, big ? 'm' : 'l'))
        for (uint32_t b = 1; b <= 1024; b *= b < 16 ? 2 : 4) point(big ? 'm' : 'l', 0, big ? 65536 : 16384, b, b, reps);
    printf("SE %u wrong\n", bad);
    return bad != 0;
}
