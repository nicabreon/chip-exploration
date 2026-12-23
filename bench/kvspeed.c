// SPDX-License-Identifier: Apache-2.0
// Input of tb/tb_kv_speed.v: the table of bench/kvstore.c with 2^18 keys, just
// loaded and after the first SKIP operations of one of its mixes, and the next N
// operations with their results.
// Usage: kvspeed MIX(0-5) N SKIP DIR
// DIR/bankB.hex: what each bank of the DRAM holds (16 bytes a line; address
// bits 0-3 byte, 4-10 column, 11-13 bank, 14 up row), DIR/ops.hex and
// DIR/want.hex; DIR/next.hex is the first node never used. The buckets are at address 0, the nodes after them.
#define main kvstore_main
#include "kvstore.c"
#undef main

int main(int argc, char **argv) {
    if (argc != 5) return 1;
    uint32_t m = atoi(argv[1]), n = atoi(argv[2]), skip = atoi(argv[3]);
    char name[300];
    K = 1u << 18;
    B = K / 2;
    limit = K + (1u << 16);
    uint32_t words = B + limit * 8;
    mem = calloc(1u << 22, 4);         // 16 MiB
    if (!mem || words > 3u << 20 || n + skip > Q) return 1;     // the lists go to 12 MiB and up
    bucket = mem;
    node = mem + B;
    fs = malloc(3 * Q * sizeof *fs);
    ops = malloc(Q * sizeof *ops);
    undo = malloc(Q * sizeof *undo);
    for (uint32_t k = 0; k < K; k++) {
        struct op o = {T_PUT, keyof(k), val0(k), 0};
        one(bucket, node, &o, hb(o.key) & (B - 1));
    }
    draw(m);
    for (uint32_t q = 0; q < skip; q++) one(bucket, node, &ops[q], hb(ops[q].key) & (B - 1));
    ops += skip;
    snprintf(name, sizeof name, "%s/next.hex", argv[4]);
    FILE *h = fopen(name, "w");
    if (!h) return 1;
    fprintf(h, "%08x\n", next_new);
    fclose(h);
    for (uint32_t b = 0; b < 8; b++) {
        snprintf(name, sizeof name, "%s/bank%u.hex", argv[4], b);
        FILE *f = fopen(name, "w");
        if (!f) return 1;
        for (uint32_t u = 0; u < 1u << 17; u++) {
            uint32_t *x = mem + 4 * ((u >> 7) << 10 | b << 7 | (u & 127));
            fprintf(f, "%08x%08x%08x%08x\n", x[3], x[2], x[1], x[0]);
        }
        fclose(f);
    }
    snprintf(name, sizeof name, "%s/ops.hex", argv[4]);
    FILE *f = fopen(name, "w");
    snprintf(name, sizeof name, "%s/want.hex", argv[4]);
    FILE *g = fopen(name, "w");
    if (!f || !g) return 1;
    for (uint32_t q = 0; q < n; q++) {
        fprintf(f, "%08x\n%08x\n%08x\n%08x\n", ops[q].typ, ops[q].key, ops[q].val, 0);
        fprintf(g, "%08x\n", one(bucket, node, &ops[q], hb(ops[q].key) & (B - 1)));
    }
    return fclose(f) | fclose(g);
}
