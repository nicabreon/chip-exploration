// SPDX-License-Identifier: Apache-2.0
// Program of tb/tb_nax_dma.v (bare metal, from address 0): writes to lines
// that it keeps in its cache, lets the testbench's DMA master read or write
// them, and checks what it sees afterwards.
// Only the first core runs it.
#include <stdint.h>
#define N 64
#define IO(a) (*(volatile uint32_t *)(uintptr_t)(0x12000000u + (a)))
#define TABLE ((volatile uint64_t *)0x80010000ul)
#define COLD ((volatile uint64_t *)0x80040000ul)

__asm__(".section .start,\"ax\"\n.globl _start\n_start: csrr t0, mhartid\n2: bnez t0, 2b\n li sp, 0x80008000\n call main\n1: j 1b\n.text\n");

static void dma(uint32_t cmd, uint32_t n) {
    __asm__ volatile("fence rw,rw");
    IO(0) = cmd;
    while (IO(4) != n) ;
    __asm__ volatile("fence rw,rw");
}

int main(void) {
    uint32_t n = 0;
    for (uint32_t r = 1; r <= 6; r++) {
        // even rounds write to lines that a DMA read left shared in the cache
        for (uint32_t i = 0; i < N; i++) if (r != 4 || i % 3 == 0) {
            uint32_t v = r * 0x10000 + i * 7 + 1;
            IO(0x1000 + 4 * i) = v;
        }
        __asm__ volatile("fence");
        if (r == 2) IO(0xc) = 1;                  // count the memory reads of this round
        __asm__ volatile("fence");
        for (uint32_t i = 0; i < N; i++) if (r != 4 || i % 3 == 0)
            TABLE[8 * i] = r * 0x10000 + i * 7 + 1;
        __asm__ volatile("fence");
        if (r == 2) IO(0x10) = N;
        dma(1, ++n);
    }
    for (uint32_t r = 0; r < 2; r++) {
        dma(2, ++n);
        uint32_t stale = 0;
        for (uint32_t i = 0; i < N; i++) for (uint32_t k = 0; k < 8; k += 7)
            stale += TABLE[8 * i + k] != 0xd000 + 16 * i + k + 65536ul * n;
        IO(8) = stale;
    }
    // independent loads of lines that are in no cache
    __asm__ volatile("fence");
    IO(0x14) = 0;
    __asm__ volatile("fence");
    uint64_t s = 0;
    for (uint32_t i = 0; i < 256; i += 8) {
        volatile uint64_t *p = COLD + 8 * i;
        s += p[0]; s += p[8]; s += p[16]; s += p[24]; s += p[32]; s += p[40]; s += p[48]; s += p[56];
    }
    __asm__ volatile("fence");
    IO(0x18) = (uint32_t)s;
    IO(0x1c) = 1;
    for (;;) ;
}
