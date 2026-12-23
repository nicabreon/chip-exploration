// SPDX-License-Identifier: Apache-2.0
// Huge pages for the walkers on the board's Linux (bench/sweep.c, kvstore.c;
// as root): map() takes up to TRY of them and keeps the longest run that lies
// one after the other in DRAM, PAGES at most, at mem, npages of them, physical
// address pa. It maps S1's registers at w and has walk_clean.v watch from pa on.
// The including file defines HP, PAGES, TRY, mem and npages.
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>
static volatile uint32_t *w;
static uint32_t pa;
static char *spare[4];                 // four of the pages left over, 0 if there are none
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
    for (int i = 0, j = 0; i < n && j < 4; i++) if (i < best || i >= best + len) spare[j++] = v[i];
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
