// SPDX-License-Identifier: Apache-2.0
// Load generator for docs/valkey-plan.md: UUID keys, JSON values, checked answers.
//
//   valkeyload PORT load WORK KEYS                         fill the server
//   valkeyload PORT run WORK KEYS DIST PIPE CONNS THREADS SECONDS
//
// WORK: session (session:UUID, JSON of about 200 bytes, 90% GET, 10% SET),
//       cache   (UUID, JSON of about 1 KB, 97% GET, 3% SET),
//       limit   (rate:UUID, a counter, 50% GET, 50% INCR).
// DIST: u (uniform) or z (Zipf, exponent 1; the popular keys lie anywhere).
// Every SET gives a lifetime of 6 to 12 hours. A connection sends PIPE commands,
// waits for the PIPE answers, checks them and goes on. A key's value follows from
// its number, so each answer can be checked: its length and the UUID in it always,
// every byte for one in 64. A run prints: commands, seconds, wrong answers, and the
// 50th and 99th percentile in microseconds of the time from sending to the last answer.
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

enum { SESSION, CACHE, LIMIT };
enum { GET, SET, INCR };
#define PMAX 256
#define INBUF (1 << 19)
#define HIST 200000   // microseconds

static int port, work, dist, pipe_n, conns, threads, loading;
static uint64_t keys;
static double seconds;
static volatile int stop;

static uint64_t mix(uint64_t x)
{
    x += 0x9e3779b97f4a7c15u;
    x = (x ^ x >> 30) * 0xbf58476d1ce4e5b9u;
    x = (x ^ x >> 27) * 0x94d049bb133111ebu;
    return x ^ x >> 31;
}
static double now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec * 1e-9;
}
static void uuid(char *o, uint64_t n)
{
    static const char hex[] = "0123456789abcdef";
    uint64_t w[2] = {mix(n), mix(n + 0x5851f42d4c957f2du)};
    w[0] = (w[0] & ~0xf000ull) | 0x4000;                        // version 4
    w[1] = (w[1] & ~(3ull << 62)) | 2ull << 62;
    for (int i = 0, d = 0; i < 36; i++)
        if (i == 8 || i == 13 || i == 18 || i == 23) o[i] = '-';
        else o[i] = hex[w[d >> 4] >> (60 - 4 * (d & 15)) & 15], d++;
}
static int key(char *o, uint64_t n)
{
    static const char *pre[] = {"session:", "", "rate:"};
    int l = (int)strlen(pre[work]);
    memcpy(o, pre[work], l);
    uuid(o + l, n);
    return l + 36;
}
// The JSON of key n; the first 44 bytes are {"id":"UUID".
static int value(char *o, uint64_t n)
{
    char u[37] = "";
    uint64_t r = mix(n ^ 0xabcdef);
    if (work == LIMIT) { *o = '1'; return 1; }
    uuid(u, n);
    if (work == SESSION)
        return sprintf(o, "{\"id\":\"%s\",\"user\":%llu,\"name\":\"user%07llu\",\"email\":\"user%07llu@example.com\",\"role\":\"%s\","
                       "\"cart\":[%llu,%llu],\"ip\":\"10.%llu.%llu.%llu\",\"seen\":%llu}", u, (unsigned long long)(r % 10000000),
                       (unsigned long long)(r % 10000000), (unsigned long long)(r % 10000000), r >> 40 & 7 ? "member" : "admin",
                       (unsigned long long)(r >> 8 & 1023), (unsigned long long)(r >> 18 & 1023), (unsigned long long)(r >> 28 & 255),
                       (unsigned long long)(r >> 36 & 255), (unsigned long long)(r >> 44 & 255), (unsigned long long)(1766000000 + (r >> 50)));
    int l = sprintf(o, "{\"id\":\"%s\",\"rows\":[", u);
    for (int i = 0; i < 12; i++) {
        r = mix(r);
        l += sprintf(o + l, "%s{\"sku\":\"%08llx\",\"title\":\"Item number %05llu\",\"price\":%llu,\"stock\":%llu}", i ? "," : "",
                     (unsigned long long)(r & 0xffffffff), (unsigned long long)(r >> 32) % 100000, (unsigned long long)(r >> 20 & 0xffff) + 100,
                     (unsigned long long)(r >> 50 & 511));
    }
    return l + sprintf(o + l, "]}");
}

// Zipf with exponent 1 by rejection-inversion (Hoermann and Derflinger 1996): rank 1 .. keys.
static double zi1, zin, zs;
static void zipf_init(void)
{
    zi1 = log(1.5) - 1, zin = log(keys + 0.5), zs = 2 - exp(log(2.5) - 0.5);
}
static uint64_t zipf(uint64_t *s)
{
    for (;;) {
        double u = zin + (double)(mix(*s += 0x9e37) >> 11) * 0x1p-53 * (zi1 - zin), x = exp(u);
        uint64_t k = (uint64_t)(x + 0.5);
        if (k < 1) k = 1;
        if (k > keys) k = keys;
        if (k - x <= zs || u >= log(k + 0.5) - 1.0 / k) return k;
    }
}

typedef struct {
    int fd, got, want, sent, out_n;
    double t;
    uint64_t id[PMAX];
    uint8_t op[PMAX];
    char *in, *out;
    int in_n;
} conn;
typedef struct {
    int me;
    uint64_t done, wrong, seed, next, end;
    uint32_t *hist;
} worker;

static void fill(worker *w, conn *c)
{
    static const int gets[] = {90, 97, 50};
    char k[64], v[2048];
    int l = 0, p = 0;
    for (; p < pipe_n; p++) {
        uint64_t id;
        int op;
        if (loading) {
            if (w->next >= w->end) break;
            id = w->next++, op = SET;
        } else {
            uint64_t r = mix(w->seed += 0x1234567);
            op = (int)(r % 100) < gets[work] ? GET : work == LIMIT ? INCR : SET;
            // 2654435761 is prime and larger than any number of keys here, so this spreads the ranks over all keys.
            id = dist == 'u' ? (uint64_t)((__uint128_t)mix(r) * keys >> 64) : (zipf(&w->seed) - 1) * 2654435761u % keys;
        }
        int kl = key(k, id);
        c->id[p] = id, c->op[p] = op;
        if (op == SET) {
            int vl = value(v, id), ttl = 21600 + (int)(mix(id + w->seed) % 21600);
            l += sprintf(c->out + l, "*5\r\n$3\r\nSET\r\n$%d\r\n%.*s\r\n$%d\r\n", kl, kl, k, vl);
            memcpy(c->out + l, v, vl), l += vl;
            l += sprintf(c->out + l, "\r\n$2\r\nEX\r\n$5\r\n%05d\r\n", ttl);
        } else
            l += sprintf(c->out + l, "*2\r\n$%d\r\n%s\r\n$%d\r\n%.*s\r\n", op == GET ? 3 : 4, op == GET ? "GET" : "INCR", kl, kl, k);
    }
    c->want = p, c->got = 0, c->in_n = 0, c->out_n = l, c->sent = 0;
    c->t = now();
}
static void push(conn *c)
{
    while (c->sent < c->out_n) {
        ssize_t n = write(c->fd, c->out + c->sent, c->out_n - c->sent);
        if (n < 0 && (errno == EAGAIN || errno == EINTR)) return;   // the rest when the socket is writable
        if (n <= 0) { perror("write"); exit(1); }
        c->sent += n;
    }
}
// Takes one answer from p, at most n bytes; returns its length, or 0 if it is not complete.
static int answer(worker *w, conn *c, const char *p, int n)
{
    char v[2048], u[37];
    const char *e = memchr(p, '\n', n);
    if (!e) return 0;
    int head = (int)(e - p) + 1, op = c->op[c->got], ok;
    uint64_t id = c->id[c->got];
    if (*p == '$') {
        int len = atoi(p + 1);
        if (len < 0) { w->wrong++; return head; }
        if (n < head + len + 2) return 0;
        const char *b = p + head;
        if (work == LIMIT) ok = op == GET && len > 0 && len < 20 && atoll(b) > 0;
        else {
            uuid(u, id);
            ok = op == GET && len > 44 && !memcmp(b + 7, u, 36);
            if (ok && !((id ^ w->done) & 63)) ok = value(v, id) == len && !memcmp(v, b, len);
        }
        w->wrong += !ok;
        return head + len + 2;
    }
    ok = op == SET ? !memcmp(p, "+OK", 3) : op == INCR && *p == ':' && atoll(p + 1) > 0;
    if (!ok && !w->wrong) fprintf(stderr, "unexpected: %.*s", head, p);
    w->wrong += !ok;
    return head;
}
static void *run(void *arg)
{
    worker *w = arg;
    int n = conns / threads + (w->me < conns % threads), ep = epoll_create1(0), live = 0;
    conn *cs = calloc(n, sizeof *cs);
    struct epoll_event ev[64];
    for (int i = 0; i < n; i++) {
        conn *c = &cs[i];
        struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
        int one = 1;
        c->fd = socket(AF_INET, SOCK_STREAM, 0);
        if (connect(c->fd, (void *)&a, sizeof a)) { perror("connect"); exit(1); }
        setsockopt(c->fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
        c->in = malloc(INBUF), c->out = malloc(pipe_n * 1400 + 64);
        struct epoll_event e = {.events = EPOLLIN | EPOLLOUT | EPOLLET, .data.ptr = c};
        fcntl(c->fd, F_SETFL, O_NONBLOCK);
        epoll_ctl(ep, EPOLL_CTL_ADD, c->fd, &e);
        fill(w, c);
        if (c->want) push(c), live++;
    }
    while (live) {
        int k = epoll_wait(ep, ev, 64, 1000);
        for (int i = 0; i < k; i++) {
            conn *c = ev[i].data.ptr;
            if (!c->want) continue;
            if (c->sent < c->out_n) push(c);
            for (;;) {
                ssize_t r = read(c->fd, c->in + c->in_n, INBUF - c->in_n);
                if (r < 0 && errno == EINTR) continue;
                if (r < 0 && errno == EAGAIN) break;
                if (r <= 0) { fprintf(stderr, "connection lost\n"); exit(1); }
                c->in_n += r;
                int at = 0, l;
                while (c->got < c->want && at < c->in_n && (l = answer(w, c, c->in + at, c->in_n - at))) at += l, c->got++, w->done++;
                memmove(c->in, c->in + at, c->in_n -= at);
                if (c->got < c->want) continue;
                double us = (now() - c->t) * 1e6;
                w->hist[us < HIST - 1 ? (int)us : HIST - 1]++;
                if (stop) c->want = 0;
                else fill(w, c);
                if (!c->want) { live--; break; }
                push(c);
            }
        }
    }
    return 0;
}

int main(int argc, char **argv)
{
    if (argc < 5) return fprintf(stderr, "see the top of the source\n"), 2;
    port = atoi(argv[1]), loading = !strcmp(argv[2], "load");
    work = *argv[3] == 's' ? SESSION : *argv[3] == 'c' ? CACHE : LIMIT;
    keys = strtoull(argv[4], 0, 0);
    if (loading) dist = 'u', pipe_n = 64, conns = 16, threads = 4;
    else {
        if (argc < 10) return 2;
        dist = *argv[5], pipe_n = atoi(argv[6]), conns = atoi(argv[7]), threads = atoi(argv[8]), seconds = atof(argv[9]);
    }
    if (pipe_n < 1 || pipe_n > PMAX || !keys || keys >= 2654435761u) return 2;
    zipf_init();
    pthread_t t[64];
    worker *w = calloc(threads, sizeof *w);
    double t0 = now();
    for (int i = 0; i < threads; i++) {
        w[i] = (worker){.me = i, .seed = mix(i + 1 + (uint64_t)(t0 * 1e6)), .next = keys * i / threads, .end = keys * (i + 1) / threads,
                        .hist = calloc(HIST, 4)};
        pthread_create(&t[i], 0, run, &w[i]);
    }
    if (loading)
        for (uint64_t d = 0;; ) {
            for (int i = 0; i < 20 && d < keys; i++) {
                usleep(100000);
                d = 0;
                for (int j = 0; j < threads; j++) d += w[j].done;
            }
            double s = now() - t0;
            fprintf(stderr, "  %3.0f%%  %.0f keys/s  ETA %.0f s\n", 100.0 * d / keys, d / s, (keys - d) / (d / s + 1));
            if (d >= keys) break;
        }
    else usleep((useconds_t)(seconds * 1e6)), stop = 1;
    double took = now() - t0;
    uint64_t done = 0, wrong = 0, all = 0, seen = 0;
    for (int i = 0; i < threads; i++) pthread_join(t[i], 0);
    for (int i = 0; i < threads; i++) {
        done += w[i].done, wrong += w[i].wrong;
        for (int h = 0; h < HIST; h++) all += w[i].hist[h];
    }
    int p50 = -1, p99 = -1;
    for (int h = 0; h < HIST && p99 < 0; h++) {
        for (int i = 0; i < threads; i++) seen += w[i].hist[h];
        if (p50 < 0 && seen * 2 >= all) p50 = h;
        if (seen * 100 >= all * 99) p99 = h;
    }
    printf("%llu %.3f %llu %d %d\n", (unsigned long long)done, took, (unsigned long long)wrong, p50, p99);
    return wrong != 0;
}
