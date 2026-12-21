// SPDX-License-Identifier: Apache-2.0
// Shared by the stage-6 B programs (docs/pembanding.md). Each program makes
// its own data with a fixed xorshift seed and ends by reporting one
// checksum: on the host (-DHOST) it prints it, on the RV32 core it stores it
// to 0x10000, which the testbench watches. No multiply or divide: the
// programs run on RV32I.
// Under Linux on the board (-DLINUX, tools/build-bench-linux.sh) done()
// prints the checksum, then for the measured region (from mark(), in dram.h)
// the core's cycles and instructions and the time in nanoseconds. Cycles and
// instructions come from Linux perf counters (perf_event_open): with the SBI
// PMU, OpenSBI keeps the hardware counters stopped until such an event starts
// them, so a bare rdcycle reads 0. They count kernel time too (timer
// interrupts during the region): the core cannot filter by mode (no Sscofpmf).
#include <stdint.h>

#ifdef HOST
#include <stdio.h>
static void done(uint32_t c) { printf("%08x\n", c); }
#elif defined(LINUX)
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <linux/perf_event.h>
static struct timespec t_mark;
static int fd_cyc = -1, fd_ins = -1;
static int perf_open(uint64_t config) {
    struct perf_event_attr a;
    memset(&a, 0, sizeof a);
    a.type = PERF_TYPE_HARDWARE;
    a.size = sizeof a;
    a.config = config;
    a.disabled = 1;
    return (int)syscall(SYS_perf_event_open, &a, 0, -1, -1, 0);
}
static void perf_start(void) {
    fd_cyc = perf_open(PERF_COUNT_HW_CPU_CYCLES);
    fd_ins = perf_open(PERF_COUNT_HW_INSTRUCTIONS);
    if (fd_cyc >= 0) ioctl(fd_cyc, PERF_EVENT_IOC_RESET, 0);
    if (fd_ins >= 0) ioctl(fd_ins, PERF_EVENT_IOC_RESET, 0);
    if (fd_ins >= 0) ioctl(fd_ins, PERF_EVENT_IOC_ENABLE, 0);
    if (fd_cyc >= 0) ioctl(fd_cyc, PERF_EVENT_IOC_ENABLE, 0);
}
static long long perf_read(int fd) {
    uint64_t v;
    if (fd < 0) return -1;
    ioctl(fd, PERF_EVENT_IOC_DISABLE, 0);
    return read(fd, &v, sizeof v) == (ssize_t)sizeof v ? (long long)v : -1;
}
static void done(uint32_t c) {
    // the clock first: stopping the counters takes system calls, which the
    // counters include but the time must not
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    long long cyc = perf_read(fd_cyc), ins = perf_read(fd_ins);
    long long ns = (long long)(t.tv_sec - t_mark.tv_sec) * 1000000000LL + (t.tv_nsec - t_mark.tv_nsec);
    printf("%08x cycles %lld instret %lld ns %lld\n", c, cyc, ins, ns);
}
#else
static void done(uint32_t c) {
    *(volatile uint32_t *)0x00010000u = c;
    for (;;) {
    }
}
#endif

static uint32_t rng = 0x12345678u;
static uint32_t xs(void) {
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
}

static uint32_t rotl(uint32_t x, int k) { return (x << k) | (x >> (32 - k)); }
