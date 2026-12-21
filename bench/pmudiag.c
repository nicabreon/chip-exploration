// SPDX-License-Identifier: Apache-2.0
// Diagnose the performance counters of the board's Linux (Rocket on LiteX):
// read the time, cycle and instret CSRs directly (catching an illegal
// instruction trap), then again with Linux perf events for cycles and
// instructions open and running, and print what perf itself reads.
// Built by tools/build-bench-linux.sh (PROGS=pmudiag); not a benchmark.
#include <errno.h>
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <linux/perf_event.h>

static sigjmp_buf jb;
static void on_sigill(int s) { (void)s; siglongjmp(jb, 1); }

#define CSR_READER(name, insn) \
    static int name(uint64_t *v) { \
        if (sigsetjmp(jb, 1)) return -1; \
        __asm__ volatile(insn " %0" : "=r"(*v)); \
        return 0; \
    }
CSR_READER(rd_time, "rdtime")
CSR_READER(rd_cycle, "rdcycle")
CSR_READER(rd_instret, "rdinstret")

static void csrs(const char *when) {
    uint64_t a[3], b[3];
    int ok[3];
    ok[0] = rd_time(&a[0]); ok[1] = rd_cycle(&a[1]); ok[2] = rd_instret(&a[2]);
    for (volatile int i = 0; i < 1000000; i++) {
    }
    rd_time(&b[0]); rd_cycle(&b[1]); rd_instret(&b[2]);
    const char *n[3] = {"time", "cycle", "instret"};
    for (int k = 0; k < 3; k++) {
        if (ok[k]) printf("PMU %s %s: trap (illegal instruction)\n", when, n[k]);
        else printf("PMU %s %s: %llu -> %llu (+%llu)\n", when, n[k],
                    (unsigned long long)a[k], (unsigned long long)b[k],
                    (unsigned long long)(b[k] - a[k]));
    }
}

static int perf_open(uint64_t config) {
    struct perf_event_attr a;
    memset(&a, 0, sizeof a);
    a.type = PERF_TYPE_HARDWARE;
    a.size = sizeof a;
    a.config = config;
    a.disabled = 1;
    int fd = (int)syscall(SYS_perf_event_open, &a, 0, -1, -1, 0);
    if (fd < 0) printf("PMU perf_event_open(%llu): %s\n", (unsigned long long)config, strerror(errno));
    return fd;
}

int main(void) {
    signal(SIGILL, on_sigill);
    csrs("bare");
    int fc = perf_open(PERF_COUNT_HW_CPU_CYCLES), fi = perf_open(PERF_COUNT_HW_INSTRUCTIONS);
    if (fc >= 0) { ioctl(fc, PERF_EVENT_IOC_RESET, 0); printf("PMU enable cycles: %d\n", ioctl(fc, PERF_EVENT_IOC_ENABLE, 0)); }
    if (fi >= 0) { ioctl(fi, PERF_EVENT_IOC_RESET, 0); printf("PMU enable instructions: %d\n", ioctl(fi, PERF_EVENT_IOC_ENABLE, 0)); }
    csrs("perf-on");
    uint64_t v;
    if (fc >= 0) printf("PMU perf cycles read: %zd value %llu\n", read(fc, &v, sizeof v), (unsigned long long)v);
    if (fi >= 0) printf("PMU perf instructions read: %zd value %llu\n", read(fi, &v, sizeof v), (unsigned long long)v);
    return 0;
}
