// SPDX-License-Identifier: Apache-2.0
// Shared by the DRAM programs of docs/memori-struktur.md (chase, embed,
// hashget). Before including it, a program defines DRAM_WORDS, the 32-bit
// words of DRAM it uses.
// - DRAMP: the DRAM area, at 0x80000000 on the RV32 core (cached by
//   rtl/ref/dcache.v), a static array on the host.
// - mark(): the measured region starts here (a store to 0x10004, which
//   tb/tb_rv32_dram.v watches).
// - PF(p): with -DPREFETCH on the RV32 core, a prefetch hint for the line of
//   p: a load from p | 0x40000000, which the cache takes as "fetch this line,
//   do not wait" (system S0+). Nothing otherwise and on the host.
#include "common.h"

#ifdef HOST
static uint32_t dram_mem[DRAM_WORDS];
#define DRAMP dram_mem
static void mark(void) {}
#define PF(p) ((void)(p))
#else
#define DRAMP ((uint32_t *)0x80000000u)
static void mark(void) { *(volatile uint32_t *)0x00010004u = 1; }
#ifdef PREFETCH
#define PF(p) ((void)*(volatile uint32_t *)((uint32_t)(p) | 0x40000000u))
#else
#define PF(p) ((void)(p))
#endif
#endif
