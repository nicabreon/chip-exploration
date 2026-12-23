// SPDX-License-Identifier: Apache-2.0
// Samples where a program is, without changing it: sample-ip TID SECONDS HZ
// or, for all threads the program has at that moment, sample-ip -PID SECONDS HZ
//
// Uses the kernel's software CPU clock (perf_event_open), so it needs neither the perf
// tool nor hardware counters, which a virtual machine often lacks. The timer's interrupt
// is taken between two instructions; while a load waits for DRAM, the instruction that
// needs it is the one found. Prints "kernel SECONDS user SECONDS" from the threads' own
// account and then each address (relative to the program) with its number of samples.
// Time in the kernel gives no sample.
#define _GNU_SOURCE
#include <dirent.h>
#include <inttypes.h>
#include <linux/perf_event.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

static void account(int tid, double *user, double *kernel)
{
    char p[64], b[1024];
    unsigned long u = 0, k = 0;
    snprintf(p, sizeof p, "/proc/%d/task/%d/stat", tid, tid);
    FILE *f = fopen(p, "r");
    if (!f || !fgets(b, sizeof b, f)) { perror(p); exit(1); }
    fclose(f);
    sscanf(strrchr(b, ')') + 2, "%*c %*d %*d %*d %*d %*d %*u %*u %*u %*u %*u %lu %lu", &u, &k);
    *user += (double)u / sysconf(_SC_CLK_TCK), *kernel += (double)k / sysconf(_SC_CLK_TCK);
}
static int cmp(const void *a, const void *b)
{
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

int main(int argc, char **argv)
{
    if (argc < 4) return 2;
    int tid = abs(atoi(argv[1])), tids[256] = {tid}, fds[256], nt = 1, PAGES = 8;
    // room for every sample, but no more: the kernel limits how much such memory a user may have
    while (PAGES * 4096.0 < atof(argv[2]) * atof(argv[3]) * 16 * 1.3 && PAGES < 1024) PAGES *= 2;
    if (*argv[1] == '-') {
        char q[64];
        struct dirent *e;
        snprintf(q, sizeof q, "/proc/%d/task", tid);
        DIR *dir = opendir(q);
        if (!dir) return perror(q), 1;
        for (nt = 0; (e = readdir(dir)) && nt < 256;)
            if (*e->d_name != '.') tids[nt++] = atoi(e->d_name);
        closedir(dir);
    }
    long pg = sysconf(_SC_PAGESIZE);
    struct perf_event_attr a = {.type = PERF_TYPE_SOFTWARE, .size = sizeof a, .config = PERF_COUNT_SW_CPU_CLOCK, .freq = 1,
                                .sample_freq = strtoull(argv[3], 0, 0), .sample_type = PERF_SAMPLE_IP, .exclude_kernel = 1, .exclude_hv = 1};
    struct perf_event_mmap_page *ms[256];
    double u0 = 0, k0 = 0, u1 = 0, k1 = 0;
    for (int i = 0; i < nt; i++) {
        fds[i] = (int)syscall(SYS_perf_event_open, &a, tids[i], -1, -1, 0);
        if (fds[i] < 0) return perror("perf_event_open"), 1;
        ms[i] = mmap(0, (PAGES + 1) * pg, PROT_READ | PROT_WRITE, MAP_SHARED, fds[i], 0);
        if (ms[i] == MAP_FAILED) return perror("mmap"), 1;
        account(tids[i], &u0, &k0);
    }
    struct timespec t = {(time_t)atof(argv[2]), (long)((atof(argv[2]) - (time_t)atof(argv[2])) * 1e9)};
    nanosleep(&t, 0);
    for (int i = 0; i < nt; i++) ioctl(fds[i], PERF_EVENT_IOC_DISABLE, 0), account(tids[i], &u1, &k1);

    // the program's first mapping, and the C library's
    char p[64], line[512], prog[256] = "", libs[64][128];
    uint64_t lo[256], hi[256], off[256];
    int which[256], maps = 0, nlib = 0;
    snprintf(p, sizeof p, "/proc/%d/maps", tid);
    FILE *f = fopen(p, "r");
    while (f && fgets(line, sizeof line, f) && maps < 256) {
        char perm[8], path[256] = "";
        uint64_t l, h, o;
        if (sscanf(line, "%" SCNx64 "-%" SCNx64 " %7s %" SCNx64 " %*s %*s %255s", &l, &h, perm, &o, path) < 5) continue;
        if (!*prog) strcpy(prog, path);
        if (perm[2] != 'x') continue;
        lo[maps] = l, hi[maps] = h, off[maps] = o, which[maps] = -1;
        if (strcmp(path, prog) && nlib < 64) snprintf(libs[nlib], 128, "%s", path), which[maps] = nlib++;
        maps++;
    }
    uint64_t n = 0, lost = 0, size = PAGES * pg, *ip = malloc(sizeof *ip * (size / 16 + 1) * nt);
    for (int i = 0; i < nt; i++) {
        uint64_t head = ms[i]->data_head;
        __sync_synchronize();
        char *d = (char *)ms[i] + pg;
        if (head > size) return fprintf(stderr, "buffer too small\n"), 1;
        for (uint64_t at = 0; at < head;) {
            struct perf_event_header *h = (void *)(d + at);
            if (h->type == PERF_RECORD_SAMPLE) ip[n++] = *(uint64_t *)(h + 1);
            else if (h->type == PERF_RECORD_LOST) lost++;
            at += h->size;
        }
    }
    printf("kernel %.2f user %.2f samples %" PRIu64 " lost %" PRIu64 "\n", k1 - k0, u1 - u0, n, lost);
    qsort(ip, n, sizeof *ip, cmp);
    for (uint64_t i = 0, j; i < n; i = j) {
        for (j = i; j < n && ip[j] == ip[i];) j++;
        const char *w = "?";
        uint64_t r = ip[i];
        for (int k = 0; k < maps; k++)
            if (ip[i] >= lo[k] && ip[i] < hi[k]) w = which[k] < 0 ? "program" : libs[which[k]], r = ip[i] - lo[k] + off[k];
        printf("%s %" PRIx64 " %" PRIu64 "\n", w, r, j - i);
    }
    return 0;
}
