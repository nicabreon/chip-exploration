// SPDX-License-Identifier: Apache-2.0
// A key-value store under a mix of GET, PUT and DELETE, on the hash table of
// bench/hashget.c (docs/structured-memory.md, step 9): B buckets, K nodes of
// 32 bytes (key, value, next), every key present at the start. Q operations
// on keys drawn with the same skew as hashget; of every 128, DELN are
// DELETEs, PUTN PUTs (a new value; the key is put back if it was deleted),
// the rest GETs. Types, keys and values are the input, made before the
// measured region (in on-chip SRAM, or for batches in DRAM); so are the
// bucket numbers for the programs that need them (the walker of S2 hashes
// keys itself).
// Each operation's result is a value (GET: the value or 0; PUT: the old
// value or 0; DELETE: the deleted value or 0); the checksum adds each result
// rotated by its operation's number, and the nodes compared. A freed node is
// reused before a new one (a stack); every version below gives the same
// table, so the same checksum.
// Versions:
// - plain (system S0): one operation after another;
// - -DPREFETCH (S0+): prefetches the bucket of operation q + 2 DIST and its
//   first node for q + DIST, as hashget;
// - -DPREFETCH -DAMAC (the strongest S0+): G operations in flight, each a
//   small state machine (Kocberber et al., VLDB 2015); one that writes does
//   not start while another on its bucket is in flight, nor any while a
//   write on its bucket is, so each bucket sees its operations in order;
// - -DWALK (S1, rtl/ref/walker.v): GETs go to the walker, WIN at a time;
//   PUT and DELETE are done by the core, after the walker's GETs are back,
//   and before the next GET the core's cache is written back so the walker
//   sees the change (the table handover of S1);
// - -DKV (S2, rtl/ref/kv_walker.v, -DKV in tb/tb_rv32_dram.v): the walker
//   owns the table; the core builds it with PUTs and then only gives
//   operations and takes results, WIN at a time, through the registers;
// - -DKV -DBATCH: as -DKV, but one command for all Q operations: the walker
//   reads them from a list in DRAM and writes the results to another; the
//   core adds them up as they arrive.
// The host build does the plain loop: same result.
#define B 8192u
#define K 16384u
#define Q 2048u
#ifndef PUTN
#define PUTN 0u
#endif
#ifndef DELN
#define DELN 0u
#endif
#ifndef DIST
#define DIST 4u
#endif
#ifndef G
#define G 8u
#endif
#define WIN 16u                    // operations outstanding at the walker
#define NODE0 16384u               // word offset of node 0 (64 KiB)
#define OPS (NODE0 + K * 8u)       // batches: the list, 4 words an operation
#define RES (OPS + Q * 4u)         // and the results
#define DRAM_WORDS (RES + Q)
#define FSN 512u                   // freed nodes kept (more than DELETEs)
#include "dram.h"

#define BUCKET(b) DRAMP[b]
#define KEY(n) DRAMP[NODE0 + ((n) << 3) + 0]
#define VAL(n) DRAMP[NODE0 + ((n) << 3) + 1]
#define NEXT(n) DRAMP[NODE0 + ((n) << 3) + 2]   // node + 1, 0 at the end
#define T_GET 0u
#define T_PUT 1u
#define T_DEL 2u

#if defined(KV) && !defined(HOST)
#ifdef LINUX
#error "S2 is in simulation only"
#endif
#define W_MASK WREG(0x0C)
#define W_VAL WREG(0x18)
#define W_OP WREG(0x14)
#define W_FIRST WREG(0x1C)
#define W_LIMIT WREG(0x2C)
#define W_LIST WREG(0x30)
#define W_RESL WREG(0x34)
#define W_N WREG(0x38)
#define W_DONE WREG(0x3C)
#endif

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

static uint32_t qkey[Q], qval[Q], qb[Q];
static uint8_t qtyp[Q];

// the software's table operations (S0, S0+, and S1's writes)
static uint32_t fs[FSN], fs_n, next_new = K;
static uint32_t probes;
static uint32_t take_node(void) { return fs_n ? fs[--fs_n] : next_new++; }
static uint32_t op_sw(uint32_t typ, uint32_t key, uint32_t val, uint32_t b) {
    uint32_t *link = &BUCKET(b), p = *link;
    while (p) {
        uint32_t n = p - 1;
        probes++;
        if (KEY(n) == key) {
            uint32_t old = VAL(n);
            if (typ == T_PUT) VAL(n) = val;
            else if (typ == T_DEL) {
                *link = NEXT(n);
                fs[fs_n++] = n;
            }
            return old;
        }
        link = &NEXT(n);
        p = *link;
    }
    if (typ == T_PUT) {
        uint32_t n = take_node();
        KEY(n) = key;
        VAL(n) = val;
        NEXT(n) = BUCKET(b);
        BUCKET(b) = n + 1;
    }
    return 0;
}

int main(void) {
    // the table: key k in node k, at the head of its chain
#if defined(KV) && !defined(HOST)
    W_BUCKETS = W_ADDR(&BUCKET(0));
    W_NODES = W_ADDR(&KEY(0));
    W_SHAPE = 5u | (0u << 8) | (1u << 12) | (2u << 16);   // 32-byte nodes: key, value, next
    W_MASK = B - 1;
    W_FIRST = 0;
    W_LIMIT = K;
    for (uint32_t k = 0, got = 0; k < K || got < K; ) {
        if (k < K && k - got < WIN) {
            W_KEY = keyof(k);
            W_VAL = xs();
            W_OP = T_PUT;
            k++;
        } else {
            uint32_t tag, val;
            W_TAKE(tag, val);
            (void)tag;
            (void)val;
            got++;
        }
    }
#else
    for (uint32_t k = 0; k < K; k++) {
        uint32_t key = keyof(k), b = hb(key) & (B - 1);
        KEY(k) = key;
        VAL(k) = xs();
        NEXT(k) = BUCKET(b);
        BUCKET(b) = k + 1;
    }
#endif
    // the operations
    for (uint32_t q = 0; q < Q; q++) {
        uint32_t u = xs() & 127u, r = (xs() & (K - 1)) >> (xs() & 15);
        qtyp[q] = u < DELN ? T_DEL : u < DELN + PUTN ? T_PUT : T_GET;
        qkey[q] = keyof(r);
        qval[q] = xs();
        qb[q] = hb(qkey[q]) & (B - 1);
    }
#if defined(KV) && defined(BATCH) && !defined(HOST)
    for (uint32_t q = 0; q < Q; q++) {
        DRAMP[OPS + 4 * q + 0] = qtyp[q];
        DRAMP[OPS + 4 * q + 1] = qkey[q];
        DRAMP[OPS + 4 * q + 2] = qval[q];
    }
    CACHE_CLEAN();                     // the list goes to DRAM, for the walker
#endif
#if defined(KV) && !defined(HOST)
    uint32_t probes0 = W_PROBES;       // the PUTs that built the table compared nodes too
#endif
    mark();
    uint32_t acc = 0;
#if defined(KV) && !defined(HOST)
#ifdef BATCH
    W_LIST = W_ADDR(&DRAMP[OPS]);
    W_RESL = W_ADDR(&DRAMP[RES]);
    W_N = Q;
    for (uint32_t q = 0, ready = 0; q < Q; q++) {
        while (q >= ready) ready = W_DONE;
        acc += rotl(DRAMP[RES + q], q & 31);
    }
#else
    uint32_t issued = 0, got = 0;
    while (got < Q) {
        while (issued < Q && issued - got < WIN) {
            W_KEY = qkey[issued];
            if (qtyp[issued] == T_PUT) W_VAL = qval[issued];
            W_OP = qtyp[issued];
            issued++;
        }
        uint32_t tag, val;
        W_TAKE(tag, val);
        acc += rotl(val, (tag - K) & 31);   // the build took tags 0 to K - 1
        got++;
    }
#endif
    probes = W_PROBES - probes0;
#elif defined(WALK) && !defined(HOST)
    // S1: GETs at the walker, writes by the core, handover before a GET that
    // follows a write
    CACHE_CLEAN();                     // the table was built through the cache
    W_BUCKETS = W_ADDR(&BUCKET(0));
    W_NODES = W_ADDR(&KEY(0));
    W_SHAPE = 5u | (0u << 8) | (1u << 12) | (2u << 16);
    // the walker tags its GETs 0, 1, 2 ...; gq maps a tag to its operation
    // (results come back in any order, so the whole map is kept)
    static uint16_t gq[Q];
    uint32_t wprobes0 = W_PROBES, issued = 0, got = 0, dirty = 0;
    for (uint32_t q = 0; q < Q; q++) {
        if (qtyp[q] == T_GET) {
            if (dirty) {
                CACHE_CLEAN();
                dirty = 0;
            }
            if (issued - got == WIN) {
                uint32_t tag, val;
                W_TAKE(tag, val);
                acc += rotl(val, gq[tag] & 31);
                got++;
            }
            gq[issued] = q;
            W_PUT(qkey[q], qb[q]);
            issued++;
        } else {
            while (got < issued) {         // the walker's GETs first
                uint32_t tag, val;
                W_TAKE(tag, val);
                acc += rotl(val, gq[tag] & 31);
                got++;
            }
            acc += rotl(op_sw(qtyp[q], qkey[q], qval[q], qb[q]), q & 31);
            dirty = 1;
        }
    }
    while (got < issued) {
        uint32_t tag, val;
        W_TAKE(tag, val);
        acc += rotl(val, gq[tag] & 31);
        got++;
    }
    probes += W_PROBES - wprobes0;
#elif defined(AMAC)
    // slot state: 0 idle, 1 bucket asked for, 2 node asked for
    // A slot that finishes takes the next operation at once, as in hashget.
    // The clash check runs only when the new operation writes or a write is
    // in flight (wfly), so GETs alone cost no more than in hashget.
    uint32_t st[G], sq[G], sp[G], *sl[G];
    uint32_t next = 0, finished = 0, wfly = 0;
    for (uint32_t g = 0; g < G; g++) st[g] = 0;
    while (finished < Q) {
        for (uint32_t g = 0; g < G; g++) {
            uint32_t s = st[g];
            if (s) {
                uint32_t q = sq[g], key = qkey[q], p, *link, old = 0;
                if (s == 1) {
                    link = &BUCKET(qb[q]);
                } else {
                    uint32_t n = sp[g];
                    probes++;
                    if (KEY(n) == key) {
                        old = VAL(n);
                        if (qtyp[q] == T_PUT) VAL(n) = qval[q];
                        else if (qtyp[q] == T_DEL) {
                            *sl[g] = NEXT(n);
                            fs[fs_n++] = n;
                        }
                        goto finish;
                    }
                    link = &NEXT(n);
                }
                p = *link;
                if (p) {
                    sp[g] = p - 1;
                    sl[g] = link;
                    PF(&KEY(p - 1));
                    st[g] = 2;
                    continue;
                }
                // not there
                if (qtyp[q] == T_PUT) {
                    uint32_t n = take_node(), b = qb[q];
                    KEY(n) = key;
                    VAL(n) = qval[q];
                    NEXT(n) = BUCKET(b);
                    BUCKET(b) = n + 1;
                }
            finish:
                acc += rotl(old, q & 31);
                finished++;
                wfly -= qtyp[q] != T_GET;
                st[g] = 0;
            }
            // take the next operation unless it clashes with one in flight
            if (next >= Q) continue;
            uint32_t b = qb[next], w = qtyp[next] != T_GET;
            if (w || wfly) {
                uint32_t clash = 0;
                for (uint32_t h = 0; h < G; h++)
                    if (st[h] && qb[sq[h]] == b && (w || qtyp[sq[h]] != T_GET)) clash = 1;
                if (clash) continue;
            }
            sq[g] = next++;
            wfly += w;
            PF(&BUCKET(b));
            st[g] = 1;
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
        acc += rotl(op_sw(qtyp[q], qkey[q], qval[q], qb[q]), q & 31);
    }
#endif
    done(acc ^ probes);
    return 0;
}
