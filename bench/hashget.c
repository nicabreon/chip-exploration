// SPDX-License-Identifier: Apache-2.0
// Hash-table GET, after a key-value store such as Redis
// (docs/structured-memory.md). B buckets (32 KiB) hold the first node of their
// chain; K nodes of 32 bytes (512 KiB) hold key, value and next, inserted at
// the head of their chain (load factor 2). Q GETs of keys drawn with a skew
// (rank r with probability about 1/r, like Zipf with s = 1); every key is
// present. Keys and bucket numbers of the queries are the input, made before
// the measured region and kept in on-chip SRAM.
// The result adds each value rotated by its query number, so it does not
// depend on the order in which GETs finish.
// With -DPREFETCH (system S0+) the loop prefetches two steps ahead, the way
// software pipelining does it by hand: the bucket of query q + 2*DIST, and
// the first node of query q + DIST (whose bucket should be in the cache by
// then). Nodes further down a chain cannot be asked for early.
// With -DPREFETCH -DAMAC (the strongest S0+) G GETs are in flight at once,
// each a small state machine (AMAC: Kocberber et al., VLDB 2015): a slot
// prefetches its next bucket or node and gives way to the next slot; when
// it comes round again the line should be in the cache. This also reaches
// the nodes further down a chain.
// With -DWALK (system S1) the core hands each GET to the walker beside the
// DRAM controller (rtl/ref/walker.v): it sets the table's shape once, then
// writes key and bucket number and reads the value back, keeping up to WIN
// GETs outstanding; the walker walks up to 8 chains at once and counts the
// nodes it compares. The host build does the plain loop: same result.
// With -DROUNDS=n the GETs run n times, every value changed in between
// (a test that a walker cache drops old lines when the table is handed over).
// With -DWALK -DBATCH (the board's walker only, rtl/board/walk_batch.v) the
// core gives one command for all Q GETs; the walker reads the two query
// arrays and writes the values itself, and the core adds them up as they
// arrive.
#define B 8192u
#define K 16384u
#define Q 2048u
#ifndef DIST
#define DIST 4u                    // GETs that the prefetches run ahead
#endif
#ifndef G
#define G 8u                       // AMAC slots, as many as the cache's MSHRs
#endif
#define WIN 16u                    // GETs outstanding at the walker (its queue depth)
#define NODE0 16384u               // word offset of node 0 (64 KiB)
#define DRAM_WORDS (NODE0 + K * 8u)
#include "dram.h"

#define BUCKET(b) DRAMP[b]
#define KEY(n) DRAMP[NODE0 + ((n) << 3) + 0]
#define VAL(n) DRAMP[NODE0 + ((n) << 3) + 1]
#define NEXT(n) DRAMP[NODE0 + ((n) << 3) + 2]   // node + 1, 0 at the end

// shift-add hashes (RV32I has no multiply)
static uint32_t ha(uint32_t x) {
    x ^= x >> 16;
    x += x << 3;
    x ^= x >> 11;
    x += x << 15;
    x ^= x >> 7;
    return x;
}
static uint32_t hb(uint32_t x) {
    x += x << 10;
    x ^= x >> 6;
    x += x << 3;
    x ^= x >> 11;
    x += x << 15;
    return x;
}
static uint32_t keyof(uint32_t k) { return ha(k + 0x9e3779b9u); }

#ifdef W_ARRAYS
W_ARRAYS                           // qkey, qb and qval where the walker can reach them
#else
static uint32_t qkey[Q], qb[Q];
#endif

int main(void) {
    for (uint32_t k = 0; k < K; k++) {
        uint32_t key = keyof(k), b = hb(key) & (B - 1);
        KEY(k) = key;
        VAL(k) = xs();
        NEXT(k) = BUCKET(b);
        BUCKET(b) = k + 1;
    }
    for (uint32_t q = 0; q < Q; q++) {
        uint32_t r = (xs() & (K - 1)) >> (xs() & 15);
        qkey[q] = keyof(r);
        qb[q] = hb(qkey[q]) & (B - 1);
    }
#ifdef ROUNDS
    // the same GETs ROUNDS times, every value changed through the cache in
    // between: a walker that kept old lines across a handover gives a wrong
    // result (rtl/ref/walker_cache.v)
    uint32_t acc = 0, probes = 0;
    for (uint32_t round = 0; round < ROUNDS; round++) {
    if (round)
        for (uint32_t k = 0; k < K; k++) VAL(k) ^= ha(k + round);
    mark();
#else
    mark();
    uint32_t acc = 0, probes = 0;
#endif
#if defined(WALK) && !defined(HOST)
    CACHE_CLEAN();                     // the table was built through the cache
    W_BUCKETS = W_ADDR(&BUCKET(0));
    W_NODES = W_ADDR(&KEY(0));
    W_SHAPE = 5u | (0u << 8) | (1u << 12) | (2u << 16);   // 32-byte nodes: key, value, next
#ifdef BATCH
    W_BATCH(qkey, qb, qval, Q);
    for (uint32_t q = 0, ready = 0; q < Q; q++) {
        while (q >= ready) ready = W_BATCH_DONE();
        acc += rotl(qval[q], q & 31);
    }
#else
    uint32_t issued = 0, got = 0;
    while (got < Q) {
        while (issued < Q && issued - got < WIN) {
            W_PUT(qkey[issued], qb[issued]);
            issued++;
        }
        uint32_t tag, val;
        W_TAKE(tag, val);
        acc += rotl(val, tag & 31);
        got++;
    }
#endif
    probes = W_PROBES;
    WALK_METER();
#elif defined(AMAC)
    // slot state: 0 idle, 1 bucket asked for, 2 node asked for
    uint32_t st[G], sk[G], sp[G], sq[G];
    uint32_t next = 0, finished = 0;
    for (uint32_t g = 0; g < G; g++) {
        st[g] = 0;
        if (next < Q) {
            sq[g] = next;
            sk[g] = qkey[next];
            sp[g] = qb[next];
            PF(&BUCKET(sp[g]));
            st[g] = 1;
            next++;
        }
    }
    while (finished < Q) {
        for (uint32_t g = 0; g < G; g++) {
            uint32_t s = st[g], p;
            if (s == 0) continue;
            if (s == 1) {
                p = BUCKET(sp[g]);
            } else {
                uint32_t n = sp[g];
                probes++;
                if (KEY(n) == sk[g]) {
                    acc += rotl(VAL(n), sq[g] & 31);
                    p = 0;
                } else {
                    p = NEXT(n);
                }
            }
            if (p) {
                sp[g] = p - 1;
                PF(&KEY(p - 1));
                st[g] = 2;
            } else {
                // this GET is over; the slot takes the next query
                finished++;
                st[g] = 0;
                if (next < Q) {
                    sq[g] = next;
                    sk[g] = qkey[next];
                    sp[g] = qb[next];
                    PF(&BUCKET(sp[g]));
                    st[g] = 1;
                    next++;
                }
            }
        }
    }
#else
    for (uint32_t q = 0; q < Q; q++) {
#ifdef PREFETCH
        if (q + 2 * DIST < Q) PF(&BUCKET(qb[q + 2 * DIST]));
        if (q + DIST < Q) {
            uint32_t h = BUCKET(qb[q + DIST]);
            if (h) PF(&KEY(h - 1));
        }
#endif
        uint32_t key = qkey[q], p = BUCKET(qb[q]);
        while (p) {
            uint32_t n = p - 1;
            probes++;
            if (KEY(n) == key) {
                acc += rotl(VAL(n), q & 31);
                break;
            }
            p = NEXT(n);
        }
    }
#endif
#ifdef ROUNDS
    }
#endif
    done(acc ^ probes);
    return 0;
}
