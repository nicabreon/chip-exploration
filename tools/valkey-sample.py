#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Where does the unchanged Valkey spend its time? Second method for step 1 of
docs/valkey-plan.md, to check tools/valkey-share.py, whose counters slow the server.

usage: valkey-sample.py [session|cache|limit ...]

Samples the main thread with tools/sample-ip.c while bench/valkeyload.c runs, and
sorts the samples by source line. Finding a key has three parts:
  hash    computing the key's hash
  bucket  reading the table and following it to a candidate; S2 would do these two
  entry   bringing the entry into the cache and comparing the key's text with it; the
          CPU still needs the entry, for its value and lifetime, so this stays
After that:
  value   prefetching the value, which is not part of finding the key
"S2 part" is hash + bucket; "all four" adds entry and value, for a walker that would
also bring those into the CPU's cache. A prefetch is not free on this PC: samples pile
up right after it (it seems to wait for the page walk), and they are booked under what
it fetches.
Shares are of all the thread's time, in the kernel too, and with I/O threads also of
the time it spins without work ("spin", an upper bound: all of the I/O threads' code).
"""
import collections
import ctypes
import os
import re
import statistics as st
import subprocess
import sys
import time

V = os.path.expanduser(os.environ.get("VALKEY", "~/downloads/valkey-9.2.2")) + "/valkey-9.2.2/src"
HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
T = HERE + "/target/valkey/"
BIG = {"session": 5_000_000, "cache": 1_500_000, "limit": 10_000_000}
RUNS = [("u", 1, 1), ("u", 16, 1), ("u", 16, 2), ("u", 16, 4), ("z", 16, 4), ("u", 1, 4)]
REPS = int(os.environ.get("REPS", 2))
CLASSES = ("hash", "bucket", "entry", "value", "copy", "memory", "spin", "other")


def libc_functions():
    """Offsets of the variants of memcmp and so on that this CPU gets."""
    lib = ctypes.CDLL(None)
    base = min(int(l.split("-")[0], 16) for l in open("/proc/self/maps") if "libc.so.6" in l)
    return {ctypes.cast(getattr(lib, f), ctypes.c_void_p).value - base: f
            for f in ("memcmp", "memcpy", "memmove", "memset", "strlen", "memchr")}


LIBC = libc_functions()
FIND = re.compile(r"^(findBucket|findKeyInBucket\w*|checkCandidateInBucket|hashtableFind\w*|hashtableIncrementalFind\w*|kvstoreHashtable\w+|"
                  r"hashtableAdd\w*|hashtableInsert\w*|hashtablePop|hashtableDelete|hashtableTwoPhase\w*|insert|rehash\w*|prefetchCommandQueueKeys|"
                  r"addKeysToIncrFindBatch|hashtablePrefetch|prefetchEntry|getNextPrefetchInfo|initBatchInfo|prefetchCommands|"
                  r"addCommandToBatch|moveToNextKey|dbFind\w*|kvstoreGetHashtable)$")
STEP = open(V + "/hashtable.c").read().split("\n")
STEP0 = next(i for i, l in enumerate(STEP) if "Current entry is prefetched. Now check" in l) + 1
STEP1 = next(i for i, l in enumerate(STEP) if "No match. Look for next candidate" in l) + 1
ENTRY0 = next(i for i, l in enumerate(STEP) if i > STEP1 and "valkey_prefetch(b->entries[pos])" in l) + 1
NET = open(V + "/networking.c").read().split("\n")
VALUE0 = next(i for i, l in enumerate(NET) if "/* Prefetch value pointers. */" in l) + 1


def classify(frames):
    names = [f for f, _, _ in frames]
    files = [p for _, p, _ in frames]
    if any(re.match(r"(siphash$|sdsHash|hashtableSdsHash|dictSdsHash|hashKey$|genericHash)", n) for n in names):
        return "hash"
    if any(re.match(r"(compareKeys|\w*KeyCompare|sdscmp|sdsKeyEqual|objectGetKey|entryGetKey|\w*GetKey$)", n) for n in names):
        return "entry"
    if names[0] == "hashtableIncrementalFindStep" and (STEP0 <= frames[0][2] < STEP1 or ENTRY0 <= frames[0][2] <= ENTRY0 + 3):
        return "entry"
    if any(n in ("markKeyAsdone", "prefetchValue") for n in names):
        return "value"
    if any(n == "prefetchCommandQueueKeys" and VALUE0 <= l < VALUE0 + 14 for n, _, l in frames):
        return "value"
    if any(FIND.match(n) for n in names):
        return "bucket"
    if any("jemalloc" in p or p.endswith("zmalloc.c") for p in files):
        return "memory"
    if any(p.endswith(("io_threads.c", "queues.c", "/ae.c", "ae_epoll.c")) for p in files) or names[-1] == "beforeSleep":
        return "spin"
    return "other"


def symbols(addresses):
    out = subprocess.run(["addr2line", "-e", V + "/valkey-server", "-f", "-i", "-a"], input="\n".join(addresses), text=True,
                         capture_output=True, check=True).stdout.splitlines()
    res, now, i = {}, None, 0
    while i < len(out):
        if out[i].startswith("0x"):
            now = res[format(int(out[i], 16), "x")] = []
            i += 1
        else:
            m = re.match(r"(.*):(\d+|\?)", out[i + 1])
            now.append((out[i].split(".")[0], m[1], int(m[2]) if m[2].isdigit() else 0))
            i += 2
    return res


def offsets():
    """File offset to address, for the program's code."""
    for l in subprocess.run(["readelf", "-lW", V + "/valkey-server"], capture_output=True, text=True).stdout.splitlines():
        w = l.split()
        if w[:1] == ["LOAD"] and "E" in w[6:-1]:
            return int(w[2], 16) - int(w[1], 16)


def sample(work, port, pid, dist, pipe, seconds):
    g = subprocess.Popen([T + "valkeyload", str(port), "run", work, str(BIG[work]), dist, str(pipe), "48", "6", str(seconds + 0.5)],
                         stdout=subprocess.PIPE, text=True)
    time.sleep(0.3)
    lines = subprocess.run([T + "sample-ip", str(pid), str(seconds), "5000"], capture_output=True, text=True, check=True).stdout.splitlines()
    done, took, wrong, *_ = g.communicate()[0].split()
    assert wrong == "0" and lines[0].endswith("lost 0")
    return float(done) / float(took), lines


print(f"{'':32}{'K cmd/s':>8} {'kernel':>7} | {'hash':>5} {'bucket':>6} {'entry':>6} {'find':>6} {'(range)':>12} | {'S2 part':>7} {'limit':>6} | {'value':>6} {'all four':>8} {'limit':>6} |"
      f" {'copy':>5} {'memory':>6} {'spin':>5} {'other':>6}", flush=True)
delta, detail = offsets(), collections.Counter()
for work in sys.argv[1:] or list(BIG):
    port = 7310
    server = subprocess.Popen([V + "/valkey-server", "--port", str(port), "--bind", "127.0.0.1", "--save", "", "--logfile", "/dev/null",
                               "--dir", "/tmp"], stdout=subprocess.DEVNULL)
    try:
        time.sleep(0.5)
        subprocess.run([T + "valkeyload", str(port), "load", work, str(BIG[work])], check=True, stdout=subprocess.DEVNULL)
        got = collections.defaultdict(list)
        for i in range(len(RUNS) * REPS):
            run = dist, pipe, io = RUNS[i % len(RUNS)]
            subprocess.run([V + "/valkey-cli", "-p", str(port), "config", "set", "io-threads", str(io)], check=True, capture_output=True)
            rate, lines = sample(work, port, server.pid, dist, pipe, 1.5)
            head = lines[0].split()
            kernel, user, n = float(head[1]), float(head[3]), int(head[5])
            count, where = collections.Counter(), {}
            rows = [(w, int(a, 16), int(k)) for w, a, k in (l.split() for l in lines[1:])]
            names = symbols([format(a + delta, "x") for w, a, _ in rows if w == "program"])
            for w, a, k in rows:
                if w == "program":
                    frames = names[format(a + delta, "x")]
                    c = classify(frames)
                    detail[c, frames[0][0]] += k
                elif w.endswith("libc.so.6"):
                    near = max((o for o in LIBC if o <= a), default=None)
                    f = LIBC[near] if near is not None and a - near < 0x800 else "?"
                    c = {"memcmp": "entry", "memcpy": "copy", "memmove": "copy"}.get(f, "other")
                    detail[c, "libc " + f] += k
                else:
                    c = "other"
                count[c] += k
            got[run].append({"rate": rate, "kernel": kernel / (kernel + user),
                             **{c: count[c] / n * user / (kernel + user) for c in CLASSES}})
        for run in RUNS:
            r = got[run]
            m = {k: st.mean(x[k] for x in r) for k in r[0]}
            find = [x["hash"] + x["bucket"] + x["entry"] for x in r]
            s2 = m["hash"] + m["bucket"]
            s4 = s2 + m["entry"] + m["value"]
            print(f"{work:9}{'uniform' if run[0] == 'u' else 'Zipf 1':9}P{run[1]:<4}io{run[2]:<5} {m['rate'] / 1e3:8.0f} {100 * m['kernel']:6.0f}% |"
                  f" {100 * m['hash']:4.1f}% {100 * m['bucket']:5.1f}% {100 * m['entry']:5.1f}% {100 * st.mean(find):5.1f}%"
                  f" ({100 * min(find):4.1f}-{100 * max(find):4.1f}) | {100 * s2:6.1f}% {1 / (1 - s2):5.2f}x | {100 * m['value']:5.1f}% {100 * s4:7.1f}% {1 / (1 - s4):5.2f}x |"
                  f" {100 * m['copy']:4.0f}% {100 * m['memory']:5.0f}% {100 * m['spin']:4.0f}% {100 * m['other']:5.0f}%", flush=True)
    finally:
        server.kill()
        server.wait()
print("\nthe functions behind it (samples)")
for c in CLASSES:
    top = [(k, f) for (d, f), k in detail.items() if d == c]
    print(f"  {c:7}" + ", ".join(f"{f} {k}" for k, f in sorted(top, reverse=True)[:9]))
