// SPDX-License-Identifier: Apache-2.0
// The walker that owns its table (system S2, rtl/board/kv_litedram.v) against
// software on the board's Linux: a key-value store far larger than any cache,
// under GETs, PUTs and DELETEs, as in bench/kvmix.c (docs/structured-memory.md,
// step 9). As root, with huge pages, as bench/sweep.c.
// The table: B buckets of 4 bytes and nodes of 32 (key, value, next), 2 keys a
// bucket. Two sizes: 34 MiB (2^20 keys) and 272 MiB (2^23 keys).
// Two phases for each size, one after the other in the same memory:
// - software: empties the buckets, loads all keys with PUTs, then runs the
//   mixes. For GETs alone also S1 (walk_batch.v; the walker reads, the CPU
//   writes), after the handover it needs whenever the table has changed;
// - S2: the CPU empties the buckets and writes back what its cache holds of the
//   table (once, as S2 must not find old lines written over its table later);
//   the walker loads all keys and runs the same operations. The CPU does not
//   touch the table in this phase.
// A mix is Q = 2^18 operations; of every 128, m0: none, m1: 3 DELETEs and 10
// PUTs, m2: 13 and 51, the rest GETs; keys uniform (U) or skewed (S, rank r with
// probability about 1/r). After each run its changes are taken back, not
// timed: every key written gets its first value again. So all methods work on
// the same table (chains may be in another order) and must give the same sum of
// results, that of the host build too.
// Software: plain; pf4, prefetching 4 operations ahead; amac8, amac16: 8 or 16
// operations in flight, one that writes never beside another on its bucket.
// The bucket numbers are worked out before the measured time for software and
// S1; S2 hashes keys itself.
// S2 (kv, kvpf): one command for the whole list; the CPU adds up the results as
// they come, kvpf prefetching them two lines ahead.
// Before a walker reads what the CPU wrote, the CPU's caches must have written
// it to DRAM. -d KIB (default 512): by reading KIB KiB of other memory, which
// pushes it out of them; several times their size, 4096 at most. -h: with
// walk_clean.v, which reads every line of the table beyond 16 MiB; it sees one
// core's L1 only. -d 0: not at all, to see that the check below notices.
// The check, after the first handover to S1: 100 times the CPU changes 128
// values, hands over, and S1 looks them up; old ones are counted ("SC").
// -t 2: two cores. The keys are divided between them by bucket (the upper half
// of the buckets is core 1's), so the software needs no locks; each core has
// its own list of 2^18 operations and its own registers of S2, which does the
// lists one after the other. The time is that until both are done, the
// operations are those of both. S1 has one set of registers: only checked.
// -c: only this check, with many sizes of -d and with -h (as KiB 1).
// Usage: kvstore [-t CORES] [-c] [-h | -d KIB] [-s] [repetitions, default 2] [sizes, log2 of the keys, default 20 23]
// -s: S2 alone, for a long test; compare the checksums with the host's.
// Prints  SW mix dist keys buckets operations table_bytes 0 checksum
// and     SN method ns ns ...
// as bench/sweep.c, and for loading the table
//         SL keys method operations ns
// (software methods take turns, 2^16 keys each), SH ns: S1's handover of the
// whole table, SE ns: S2's start (empty buckets, write back), and SK the nodes
// S2 forgot: its stack of freed nodes is finite, and what does not fit is lost
// until the table is built anew.
// SB: something is wrong.
// With -DHOST: plain software only: the checksums to compare with.
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <pthread.h>
#include <sched.h>
#define HP (2u << 20)
#define CORES 2u
static unsigned T = 1;                 // threads, one a core
static __thread uint32_t me;
#define PAGES (T == 1 ? 143u : 148u)   // 286 MiB
#define TRY 200
#define Q (1u << 18)
#define LOAD (1u << 16)                // keys a command when loading
#define T_GET 0u
#define T_PUT 1u
#define T_DEL 2u

// all threads do the same steps; ALL() waits for the others
static uint32_t here, step;
static void ALL(void) {
    uint32_t s = __atomic_load_n(&step, __ATOMIC_ACQUIRE);
    if (__atomic_add_fetch(&here, 1, __ATOMIC_ACQ_REL) == T) {
        here = 0;
        __atomic_store_n(&step, s + 1, __ATOMIC_RELEASE);
    } else while (__atomic_load_n(&step, __ATOMIC_ACQUIRE) == s) ;
}
#define ONE(...) do { ALL(); if (me == 0) { __VA_ARGS__; } ALL(); } while (0)

static __thread uint32_t rng;
static uint32_t xs(void) { rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5; return rng; }
static inline uint32_t rotl(uint32_t x, int k) { return (x << k) | (x >> ((32 - k) & 31)); }
static uint32_t ha(uint32_t x) { x ^= x >> 16; x += x << 3; x ^= x >> 11; x += x << 15; x ^= x >> 7; return x; }
static uint32_t hb(uint32_t x) { x += x << 10; x ^= x >> 6; x += x << 3; x ^= x >> 11; x += x << 15; return x; }
static uint32_t keyof(uint32_t k) { return ha(k + 0x9e3779b9u); }
static uint32_t val0(uint32_t k) { return ha(k ^ 0x5bd1e995u) | 1; }      // a key's first value

static uint32_t *mem, npages, bad;
#ifdef HOST
#define PF(p) ((void)(p))
static void map(void) {
    npages = PAGES;
    mem = aligned_alloc(HP, (size_t)PAGES * HP);
}
#else
#define PF(p) __asm__ volatile("lw zero, 0(%0)" : : "r"(p) : "memory")
#include "hugemap.h"
#endif

static long long now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000000000LL + t.tv_nsec;
}

// the table, then at the end of the memory what the walkers read and write
static uint32_t K, B, limit;
static __thread uint32_t n_ops;
static uint32_t *bucket, *node;
struct op { uint32_t typ, key, val, pad; };
static __thread struct op *ops, *undo, *todo;   // the mix, what takes it back, the list to run now
static __thread uint32_t n_undo;
static __thread uint32_t *res, *qb, *qkey, *qval;

// ---- software
static __thread uint32_t *fs, fs_n, next_new;    // freed nodes, all of them; each core has its share of the nodes
static inline uint32_t take_node(void) { return fs_n ? fs[--fs_n] : next_new++; }
static inline __attribute__((always_inline)) uint32_t one(uint32_t *const bk, uint32_t *const nd, const struct op *o, uint32_t b) {
    uint32_t *link = &bk[b], p = *link;
    while (p) {
        uint32_t *y = &nd[(p - 1) << 3];
        if (y[0] == o->key) {
            uint32_t old = y[1];
            if (o->typ == T_PUT) y[1] = o->val;
            else if (o->typ == T_DEL) {
                *link = y[2];
                fs[fs_n++] = p - 1;
            }
            return old;
        }
        link = &y[2];
        p = *link;
    }
    if (o->typ == T_PUT) {
        uint32_t n = take_node(), *y = &nd[n << 3];
        y[0] = o->key;
        y[1] = o->val;
        y[2] = bk[b];
        bk[b] = n + 1;
    }
    return 0;
}
static inline __attribute__((always_inline)) uint32_t loop(uint32_t D) {
    uint32_t *const bk = bucket, *const nd = node, acc = 0;
    const uint32_t *const qu = qb, n = n_ops;
    const struct op *const o = todo;
    for (uint32_t q = 0; q < n; q++) {
        if (D && q + 2 * D < n) PF(&bk[qu[q + 2 * D]]);
        if (D && q + D < n) {
            uint32_t h = bk[qu[q + D]];
            if (h) PF(&nd[(h - 1) << 3]);
        }
        acc += rotl(one(bk, nd, &o[q], qu[q]), q & 31);
    }
    return acc;
}
static __attribute__((noinline)) uint32_t plain(void) { return loop(0); }
static __attribute__((noinline)) uint32_t pf4(void) { return loop(4); }

// G operations in flight. Two on one bucket clash if one of them writes; a
// count for each value of a bucket number's low 8 bits finds that with one
// look (and now and then holds back an operation that need not wait).
static inline __attribute__((always_inline)) uint32_t amac(uint32_t G) {
    uint32_t *const bk = bucket, *const nd = node, *sl[16], *link;
    const uint32_t *const qu = qb, n = n_ops;
    const struct op *const o = todo;
    uint32_t sp[16], sq[16], st[16], next = 0, finished = 0, wfly = 0, acc = 0, p, old;
    uint8_t cnt[256];
    memset(cnt, 0, sizeof cnt);
    for (uint32_t g = 0; g < G; g++) st[g] = 0;
    while (finished < n) for (uint32_t g = 0; g < G; g++) {
        if (st[g]) {
            uint32_t q = sq[g];
            if (st[g] == 1) link = &bk[qu[q]];
            else {
                uint32_t *y = &nd[(sp[g] - 1) << 3];
                if (y[0] == o[q].key) {
                    old = y[1];
                    if (o[q].typ == T_PUT) y[1] = o[q].val;
                    else if (o[q].typ == T_DEL) {
                        *sl[g] = y[2];
                        fs[fs_n++] = sp[g] - 1;
                    }
                    goto finish;
                }
                link = &y[2];
            }
            p = *link;
            if (p) {
                sp[g] = p;
                sl[g] = link;
                PF(&nd[(p - 1) << 3]);
                st[g] = 2;
                continue;
            }
            old = 0;
            if (o[q].typ == T_PUT) {
                uint32_t m = take_node(), *y = &nd[m << 3], b = qu[q];
                y[0] = o[q].key;
                y[1] = o[q].val;
                y[2] = bk[b];
                bk[b] = m + 1;
            }
        finish:
            acc += rotl(old, q & 31);
            finished++;
            wfly -= o[q].typ != T_GET;
            cnt[qu[q] & 255]--;
            st[g] = 0;
        }
        if (next >= n) continue;
        uint32_t b = qu[next], w = o[next].typ != T_GET;
        if ((w || wfly) && cnt[b & 255]) continue;
        cnt[b & 255]++;
        sq[g] = next++;
        wfly += w;
        PF(&bk[b]);
        st[g] = 1;
    }
    return acc;
}
static __attribute__((noinline)) uint32_t amac8(void) { return amac(8); }
static __attribute__((noinline)) uint32_t amac16(void) { return amac(16); }

// ---- the walkers
#ifndef HOST
#define FENCE() __asm__ volatile("fence" ::: "memory")
static volatile uint32_t *s2;          // S2's registers
static uint32_t used;                  // bytes of the table
static uint32_t disp = 512;            // KiB to read; 1: walk_clean.v
static uint32_t hand(void) {
    FENCE();
    if (disp != 1) {
        // The loop must touch no other memory: caches that evict by pseudo-LRU never
        // evict the neighbour of a line that is used all the time.
        for (uint32_t i = 0, left = disp * 1024; left; i++) {
            const char *x = spare[i], *end = x + (left < HP ? left : HP);
            left -= end - x;
            for (; x != end; x += 64) __asm__ volatile("lw zero, 0(%0)" : : "r"(x));
        }
        FENCE();
        return 0;
    }
    *(volatile uint64_t *)&w[0xa0 / 4] = (uint64_t)((used + 63) / 64) << 32 | pa;
    while (w[0xa8 / 4]) ;
    return 0;
}
static inline __attribute__((always_inline)) uint32_t add_up(const uint32_t *const v, volatile uint32_t *const done, int ahead) {
    uint32_t acc = 0;
    const uint32_t n = n_ops;
    for (uint32_t q = 0; q < n;) {
        uint32_t ready = *done;
        FENCE();
        for (; q < ready; q++) {
            if (ahead && (q & 15) == 0 && q + 32 < ready) PF(&v[q + 32]);
            acc += rotl(v[q], q & 31);
        }
    }
    return acc;
}
static __attribute__((noinline)) uint32_t s1_walk(void) {
    w[0] = WADDR(bucket);
    w[1] = WADDR(node);
    w[2] = 5u | (0u << 8) | (1u << 12) | (2u << 16);
    FENCE();
    *(volatile uint64_t *)&w[0x80 / 4] = (uint64_t)WADDR(qb) << 32 | WADDR(qkey);
    *(volatile uint64_t *)&w[0x88 / 4] = (uint64_t)n_ops << 32 | WADDR(qval);
    uint32_t acc = add_up(qval, &w[0x90 / 4], 1);
    while (w[0x94 / 4]) ;
    return acc;
}
static void s2_start(void) {           // the list is written, begin
    s2[0x30 / 4 + 4 * me] = WADDR(todo);
    s2[0x34 / 4 + 4 * me] = WADDR(res);
    FENCE();
    s2[0x38 / 4 + 4 * me] = n_ops;
}
static __attribute__((noinline)) uint32_t kv(void) { s2_start(); return add_up(res, &s2[0x3c / 4 + 4 * me], 0); }
static __attribute__((noinline)) uint32_t kvpf(void) { s2_start(); return add_up(res, &s2[0x3c / 4 + 4 * me], 1); }
#endif

struct method { const char *name; uint32_t (*f)(void); };
static const struct method SW[] = {{"plain", plain}, {"pf4", pf4}, {"amac8", amac8}, {"amac16", amac16}};
#ifdef HOST
#define NSW 1u
#else
#define NSW 4u
static const struct method S2[] = {{"kv", kv}, {"kvpf", kvpf}};
#endif
#define RMAX 16
#define MIXES 6u
static const uint32_t DELN[] = {0, 3, 13}, PUTN[] = {0, 10, 51};
static long long ns[MIXES][8][RMAX];   // plain pf4 amac8 amac16 kv kvpf walk
static uint32_t sum[MIXES], have[MIXES], s2_only;

static int mine(uint32_t key) { return T == 1 || (uint32_t)((uint64_t)(hb(key) & (B - 1)) * T / B) == me; }
static void buckets_of(const struct op *o) { for (uint32_t q = 0; q < n_ops; q++) qb[q] = hb(o[q].key) & (B - 1); }
static void draw(uint32_t m) {         // mix m: the operations and what takes them back
    uint32_t del = DELN[m >> 1], put = PUTN[m >> 1];
    rng = 0x2545f491u + m * 0x01000193u + me * 0x9e3779b9u;
    n_ops = Q;                         // loading has set another number
    n_undo = 0;
    for (uint32_t q = 0; q < Q; q++) {
        uint32_t u = xs() & 127, r = xs() & (K - 1);
        if (m & 1) r >>= xs() & 15;
        if (!mine(keyof(r))) { q--; continue; }
        ops[q].typ = u < del ? T_DEL : u < del + put ? T_PUT : T_GET;
        ops[q].key = keyof(r);
        ops[q].val = xs() | 1;
        ops[q].pad = 0;
        if (ops[q].typ != T_GET) undo[n_undo++] = (struct op){T_PUT, ops[q].key, val0(r), 0};
    }
}
static void run(uint32_t m, uint32_t col, const char *name, uint32_t (*f)(void), uint32_t (*back)(void), uint32_t r) {
    n_ops = Q;
    todo = ops;
    if (back == plain) buckets_of(ops);
    static uint32_t part[CORES];
    ALL();
    long long t = now();
    uint32_t c = f();
    part[me] = c;
    ALL();
    t = now() - t;
    if (me == 0) {
    for (uint32_t i = 1; i < T; i++) c += rotl(part[i], 7 * i);
    ns[m][col][r] = t;
    if (!have[m]) { have[m] = 1; sum[m] = c; }
    if (c != sum[m]) { bad++; printf("SB mix %u keys %u %s repetition %u: %08x, want %08x\n", m, K, name, r, c, sum[m]); }
    }
    ALL();
    if (n_undo && back) {
        n_ops = n_undo;
        todo = undo;
        if (back == plain) buckets_of(undo);
        back();
    }
}
static void load(const struct method *M, uint32_t nm, uint32_t r) {
    long long t[4] = {0}, a;
    uint32_t n[4] = {0};
    const uint32_t many = LOAD * T;
    todo = ops;
    for (uint32_t c = 0; c < K / many; c++) {
        n_ops = 0;
        for (uint32_t k = c * many; k < (c + 1) * many; k++) if (mine(keyof(k))) ops[n_ops++] = (struct op){T_PUT, keyof(k), val0(k), 0};
        if (M == SW) buckets_of(ops);
        uint32_t i = (c + r) % nm;
        ALL();
        a = now();
        uint32_t x = M[i].f();
        ALL();
        t[i] += now() - a;
        n[i] += many;
        if (x) { bad++; printf("SB loading %u keys: %08x\n", K, x); }
    }
    if (me == 0) for (uint32_t i = 0; i < nm; i++) printf("SL %u %s %u %lld\n", K, M[i].name, n[i], t[i]);
}

#ifndef HOST
static uint32_t only_check;
static void check(void) {              // S1 must see what the CPU has just written
    static struct op c[128];
    uint32_t bad_ones = 0, old_ones = 0, seen = 0, rounds = disp == 1 ? 3 : 100;
    long long spent = 0, t;
    rng = 0x2545f491u;
    n_ops = 128;
    for (uint32_t r = 0; r < rounds; r++) {
        for (uint32_t q = 0; q < 128; q++) {                    // the lists first: writing them empties caches, too
            uint32_t k = xs() & (K - 1);
            c[q] = (struct op){T_PUT, keyof(k), val0(k) ^ (r + 1) << 8, 0};
            qkey[q] = c[q].key;
            qb[q] = hb(c[q].key) & (B - 1);
        }
        for (uint32_t q = 0; q < 128; q++) one(bucket, node, &c[q], hb(c[q].key) & (B - 1));
        t = now();
        hand();
        spent += now() - t;
        s1_walk();
        for (uint32_t q = 0; q < 128; q++) {
            bad_ones += qval[q] != c[q].val;
            old_ones += qval[q] == (c[q].val ^ (r + 1) << 8);
        }
        seen += 128;
        for (uint32_t q = 0; q < 128; q++) {                    // as it was
            c[q].val ^= (r + 1) << 8;
            one(bucket, node, &c[q], hb(c[q].key) & (B - 1));
        }
    }
    hand();
    printf("SC %u KiB %u: wrong %u of %u, %u the old value, %lld ns a handover\n", K, disp, bad_ones, seen, old_ones, spent / rounds);
    if (bad_ones && !only_check) { bad++; puts("SB the walker saw old lines"); }
}
#endif

static void size(uint32_t logk, uint32_t reps) {
    const uint32_t fixed = 33 * Q, end = npages * (HP / 4) - T * (fixed / 4);     // bytes; words
    ONE(K = 1u << logk;
        B = K / 2;
        bucket = mem;
        node = mem + B;
        limit = K + (end - B - K * 8) / 8;                    // nodes there is room for
        memset(have, 0, sizeof have));
    if (B * 4 + K * 32 + (1u << 22) > end * 4) { if (me == 0) printf("SX %u\n", K); return; }
    ops = (struct op *)(mem + end + me * (fixed / 4));
    res = (uint32_t *)(ops + Q);
    qb = res + Q;
    undo = (struct op *)(qb + Q);      // half of Q and some more; S1's lists too, as GETs need no undo
    qkey = (uint32_t *)undo;
    qval = qkey + Q;
#ifndef HOST
    long long t;
#endif
    for (uint32_t r = 0; r < reps; r++) {
        // software
        if (s2_only) goto s2_phase;
        ONE(memset(bucket, 0, B * 4));
        fs_n = 0;
        next_new = me * (limit / T);
        load(SW, NSW, r);
#ifndef HOST
        ONE(used = T == 1 ? B * 4 + K * 32 : end * 4;
            t = now();
            hand();
            printf("SH %u %lld\n", K, now() - t);
            check());
#endif
#ifndef HOST
        if (only_check) {
            static const uint32_t D[] = {0, 8, 16, 32, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 1, 0, 64, 512, 4096, 8192};
            if (me == 0) for (uint32_t i = 0; i < sizeof D / 4; i++) if (D[i] < 2 || spare[(D[i] - 1) / 2048]) { disp = D[i]; check(); }
            ALL();
            return;
        }
#endif
        for (uint32_t m = 0; m < MIXES; m++) {
            draw(m);
#ifndef HOST
            if (m < 2 && T == 1) {
                buckets_of(ops);
                for (uint32_t q = 0; q < Q; q++) qkey[q] = ops[q].key;
                run(m, 6, "walk", s1_walk, 0, r);
            }
#endif
            for (uint32_t i = 0; i < NSW; i++) run(m, (i + r) % NSW, SW[(i + r) % NSW].name, SW[(i + r) % NSW].f, plain, r);
        }
        if (next_new > (me + 1) * (limit / T)) { bad++; puts("SB software ran out of nodes"); }
    s2_phase:;
#ifndef HOST
        ALL();
        if (me == 0) {
        t = now();
        memset(bucket, 0, B * 4);
        used = end * 4;                // the spare nodes too
        hand();
        printf("SE %u %lld\n", K, now() - t);
        s2[0] = WADDR(bucket);
        s2[1] = WADDR(node);
        s2[2] = 5u | (0u << 8) | (1u << 12) | (2u << 16);
        s2[0x0c / 4] = B - 1;
        s2[0x1c / 4] = 0;
        s2[0x2c / 4] = limit;
        }
        ALL();
        load(S2, 2, r);
        for (uint32_t m = 0; m < MIXES; m++) {
            draw(m);
            for (uint32_t i = 0; i < 2; i++) run(m, 4 + (i + r) % 2, S2[(i + r) % 2].name, S2[(i + r) % 2].f, kv, r);
        }
        ALL();
        if (me == 0) printf("SK %u forgotten %u refused %u\n", K, s2[0x1c / 4], s2[0x2c / 4]);
        if (me == 0 && s2[0x2c / 4]) { bad++; puts("SB PUTs refused"); }
        ALL();
#endif
        fflush(stdout);
    }
    if (me) return;
    for (uint32_t m = 0; m < MIXES; m++) {
        printf("SW m%u %s %u %u %u %u 0 %08x\n", m >> 1, m & 1 ? "skewed" : "uniform", K, B, Q * T, B * 4 + K * 32, sum[m]);
#ifndef HOST
        static const char *const N[] = {"plain", "pf4", "amac8", "amac16", "kv", "kvpf", "walk"};
        for (uint32_t c = 0; c < (m < 2 && T == 1 ? 7 : 6); c++) {
            printf("SN %s", N[c]);
            for (uint32_t r = 0; r < reps; r++) printf(" %lld", s2_only && c != 4 && c != 5 ? 0 : ns[m][c][r]);
            puts("");
        }
#endif
    }
    fflush(stdout);
}

static uint32_t reps, sizes[8], n_sizes;
static void *core(void *arg) {
    me = (uint32_t)(uintptr_t)arg;
#ifndef HOST
    cpu_set_t c;
    CPU_ZERO(&c);
    CPU_SET(me, &c);
    if (sched_setaffinity(0, sizeof c, &c)) { perror("core"); exit(1); }
#endif
    fs = malloc(sizeof *fs * 3 * Q);
    for (uint32_t i = 0; i < n_sizes; i++) size(sizes[i], reps);
    ALL();
    return 0;
}

int main(int argc, char **argv) {
    if (argc > 2 && !strcmp(argv[1], "-t")) { T = strtoul(argv[2], 0, 0); argc -= 2; argv += 2; }
    if (T < 1 || T > CORES) { puts("one or two cores"); return 1; }
#ifndef HOST
    if (argc > 1 && !strcmp(argv[1], "-c")) { only_check = 1; argc--; argv++; }
    if (argc > 1 && !strcmp(argv[1], "-h")) { disp = 1; argc--; argv++; }
    if (argc > 2 && !strcmp(argv[1], "-d")) { disp = strtoul(argv[2], 0, 0) & ~1u; argc -= 2; argv += 2; }
    if (disp > 8192) disp = 8192;
#endif
    if (argc > 1 && !strcmp(argv[1], "-s")) { s2_only = 1; argc--; argv++; }
    reps = argc > 1 ? strtoul(argv[1], 0, 0) : 2;
    if (reps < 1 || reps > RMAX) reps = 2;
#ifdef HOST
    reps = 1;
#endif
    map();
#ifndef HOST
    if (disp > 1 && !spare[(disp - 1) / 2048]) { puts("no huge page left to read"); return 1; }
    s2 = mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, open("/dev/mem", O_RDWR | O_SYNC), 0x13001000);
    if ((void *)s2 == MAP_FAILED) { perror("S2"); return 1; }
#endif
    long long t = now();
    for (int i = 2; i < argc && n_sizes < 8; i++) sizes[n_sizes++] = strtoul(argv[i], 0, 0);
    if (!n_sizes) { sizes[0] = 20; sizes[1] = 23; n_sizes = 2; }
    pthread_t th;
    if (T > 1 && pthread_create(&th, 0, core, (void *)1)) { puts("no second thread"); return 1; }
    core(0);
    printf("SZ %u wrong, %lld s\n", bad, (now() - t) / 1000000000);
    return bad != 0;
}
