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
// - W_*: the registers of the walker beside the DRAM controller (system
//   S1), on the RV32 core only.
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
// registers of the walker (rtl/ref/walker.v, system S1)
#define WREG(o) (*(volatile uint32_t *)(0x00020000u + (o)))
#define W_BUCKETS WREG(0x00)
#define W_NODES WREG(0x04)
#define W_SHAPE WREG(0x08)
#define W_KEY WREG(0x10)
#define W_GO WREG(0x14)
#define W_RTAG WREG(0x20)
#define W_RVAL WREG(0x24)
#define W_PROBES WREG(0x28)
// write back every dirty line of the data cache, so that the walker, which
// reads DRAM directly, sees what the core wrote
#define CACHE_CLEAN() (*(volatile uint32_t *)0x00030000u = 1)
#endif
