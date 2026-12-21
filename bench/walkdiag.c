// SPDX-License-Identifier: Apache-2.0
// Diagnostic for the walker on the board (tools/soc_nexys_walker.py), run as
// root under Linux: what one register access costs the core. A GET takes one
// 64-bit write and one 64-bit read, so this bounds GETs per second whatever
// the walker does. Prints "WD what ns_per_access" (average of N).
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/mman.h>
#include <time.h>
#define N 20000
static long long now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000000000LL + t.tv_nsec;
}
int main(void) {
    int f = open("/dev/mem", O_RDWR | O_SYNC);
    volatile char *w = mmap(0, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, f, 0x13000000);
    if (f < 0 || w == MAP_FAILED) return 1;
    // 0x28: nodes compared, 0x48: meter, 0x60: nothing; none has a side effect
#define T(name, op) do { long long t = now(); for (int i = 0; i < N; i++) { op; } \
        printf("WD %s %lld\n", name, (now() - t) / N); } while (0)
    T("empty", __asm__ volatile(""));
    T("read64-walker", (void)*(volatile uint64_t *)(w + 0x28));
    T("read64-meter", (void)*(volatile uint64_t *)(w + 0x48));
    T("write64", *(volatile uint64_t *)(w + 0x60) = 0);
    T("write32", *(volatile uint32_t *)(w + 0x60) = 0);
    T("write64+read64", *(volatile uint64_t *)(w + 0x60) = 0; (void)*(volatile uint64_t *)(w + 0x28));
    return 0;
}
