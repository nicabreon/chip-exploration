#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""How much of a database's time could the walker S2 take over? See docs/hashjoin-share.md.

usage: duckdb-sample.py tpch5|tpch10|joins THREADS [QUERY...]

Samples the unchanged official DuckDB 2.0.1 ($DUCKDB, default ~/downloads/duckdb-2.0.1,
filled by tools/duckdb-get.sh) with tools/sample-ip.c while a query runs again and again,
and sorts the samples by function. The hash join's parts:
  hash    computing the hashes of the keys
  probe   reading the table of pointers and following it to a candidate
  match   comparing the key with the row found (the first touch of that row)
  chain   going on to the next row with the same key
  insert  putting the rows into the table
S2 could do these five ("S2 part"). Comparing the key is also what brings the row into the
CPU's cache. If S2 did it, the CPU would still wait for the row when it copies the columns,
so "sure" leaves the comparison out: the part S2 takes over in any case. "3x" is the
query's speedup if S2 does that part three times as fast. Not S2's, but the join's:
  gather  copying the other columns of the rows found
  build   writing the rows of the smaller table into memory
  bloom   the Bloom filter and the bitmap of keys that spare probes
Another table, not the join's:
  group   finding and growing the groups of GROUP BY and DISTINCT. S2 has no command for it,
          but it is a table of the same kind; "+group" is the limit if S2 took it over too.
"gather" and "build", and "match" a little, also hold work for GROUP BY.
Everything else is "rest". Shares are of the time of all threads, in the kernel too.
A second and independent measure, with one thread only: the share DuckDB's own profiler
gives to the hash joins, next to the sum of all the join's parts above.
"""
import bisect
import collections
import ctypes
import json
import os
import re
import subprocess
import sys
import time

HOME = os.path.expanduser(os.environ.get("DUCKDB", "~/downloads/duckdb-2.0.1"))
HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROG, T = HOME + "/cli/duckdb", HERE + "/target/duckdb/"
S2 = ("hash", "probe", "match", "chain", "insert")
CLASSES = S2 + ("group", "gather", "build", "bloom", "rest")
RULES = [(c, re.compile(p)) for c, p in (
    ("group", r"GroupedAggregateHashTable"),
    ("bloom", r"BloomFilter|PrefixRange"),
    ("insert", r"InsertHashes|InsertRowToEntry|InitializePointerTable|JoinHashTable::Finalize"),
    ("probe", r"GetRowPointers|ProbeForPointers"),
    ("chain", r"AdvancePointers|NextInnerJoin|ScanInnerJoin|ResolvePredicates|ScanKeyMatches|ScanStructure::"),
    ("match", r"RowMatcher|TemplatedMatch|MatchLoop|GenericNestedMatch"),
    ("hash", r"VectorOperations::(Combine)?Hash|HashLoop|TemplatedLoopHash|TightLoopHash|TemplatedLoopCombineHash|HashTypeSwitch|CombineHashTypeSwitch|murmurhash|MurmurHash"),
    ("gather", r"Gather|DataCollection::Scan"),
    ("build", r"JoinHashTable::Build|TupleData\w*Scatter|TupleDataCollection|TupleDataAllocator|PartitionedTupleData|RadixPartition|ComputePartitionIndices"))]


def symbols():
    lines = subprocess.run(["nm", "-C", "--defined-only", PROG], capture_output=True, text=True, check=True).stdout.splitlines()
    syms = sorted({int(l[:16], 16): l[19:] for l in lines if l[17] in "tTwWiu"}.items())
    return [a for a, _ in syms], [n for _, n in syms]


def segments():
    out = subprocess.run(["readelf", "-lW", PROG], capture_output=True, text=True, check=True).stdout.splitlines()
    return [(int(w[1], 16), int(w[4], 16), int(w[2], 16)) for w in map(str.split, out) if w[:1] == ["LOAD"]]


def libc():
    lib = ctypes.CDLL(None)
    base = min(int(l.split("-")[0], 16) for l in open("/proc/self/maps") if "libc.so.6" in l)
    return {ctypes.cast(getattr(lib, f), ctypes.c_void_p).value - base: f for f in ("memcmp", "memcpy", "memmove", "memset", "strlen")}


ADDR, NAME = symbols()
SEGS, LIBC = segments(), libc()


def name(where, offset):
    if where == "program":
        for off, size, addr in SEGS:
            if off <= offset < off + size:
                return NAME[bisect.bisect(ADDR, offset - off + addr) - 1]
    near = max((o for o in LIBC if o <= offset), default=None)
    return "libc " + (LIBC[near] if "libc.so" in where and near is not None and offset - near < 0x800 else "?")


def classify(n):
    return next((c for c, p in RULES if p.search(n)), "rest")


class Shell:
    def __init__(self, db, threads):
        self.p = subprocess.Popen([PROG, "-readonly", db], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        self.run(f"set extension_directory='{HOME}/ext'; load tpch; set threads={threads};")

    def send(self, sql):
        self.p.stdin.write(f".output /dev/null\n{sql}\n.output\n.print MARK\n")
        self.p.stdin.flush()

    def wait(self):
        while "MARK" not in (l := self.p.stdout.readline()):
            assert l, "duckdb ended"

    def run(self, sql):
        t = time.time()
        self.send(sql)
        self.wait()
        return time.time() - t


def profiled(todo, db):
    """Share of the hash joins in DuckDB's own profile."""
    f, sh, out = T + "profile.json", Shell(db, 1), {}
    sh.run(f"set enable_profiling='json'; set profiling_output='{f}';")
    for q, sql in todo.items():
        sh.run(sql)
        os.path.exists(f) and os.unlink(f)
        sh.run(sql)
        time_of = collections.Counter()

        def walk(o):
            time_of[o["type"] == "HASH_JOIN"] += o["timing"]
            for c in o.get("children", []):
                walk(c)
        for o in json.load(open(f))["operator"]:
            walk(o)
        out[q] = time_of[True] / sum(time_of.values())
    os.unlink(f)
    sh.p.stdin.close()
    sh.p.wait()
    return out


JOINS = {
    "one row each": "select sum(b.a), count(*) from probe join build b using (k);",
    "count only": "select count(*) from probe join build b using (k);",
    "half found": "select sum(b.a), count(*) from probe p join build b on b.k = p.k2;",
    "four columns": "select sum(b.a), sum(b.b), sum(b.c), sum(b.d) from probe join build b using (k);",
}
what, threads = sys.argv[1], int(sys.argv[2])
db = T + what + ".db"
if what != "joins":
    todo = {f"Q{i}": f"pragma tpch({i});" for i in map(int, sys.argv[3:] or range(1, 23))}
else:
    todo = {k: v for k, v in JOINS.items() if not sys.argv[3:] or k in sys.argv[3:]}
sh = Shell(db, threads)
print(f"{'threads ' + str(threads):14}{'ms':>6} {'kernel':>6} | " + " ".join(f"{c:>6}" for c in S2) + f" | {'S2 part':>7} {'3x':>5} | {'sure':>6} {'3x':>5} {'limit':>5} {'+group':>6} | "
      + " ".join(f"{c:>6}" for c in CLASSES[5:]), flush=True)
detail, rows, start = collections.Counter(), [], time.time()


def line(q, ms, kernel, m):
    s2 = sum(m[c] for c in S2)
    sure = s2 - m["match"]
    print(f"{q:14}{ms:6.0f} {100 * kernel:5.0f}% | " + " ".join(f"{100 * m[c]:5.1f}%" for c in S2)
          + f" | {100 * s2:6.1f}% {1 / (1 - s2 * 2 / 3):4.2f}x | {100 * sure:5.1f}% {1 / (1 - sure * 2 / 3):4.2f}x {1 / (1 - sure):4.2f}x {1 / (1 - sure - m['group']):5.2f}x | "
          + " ".join(f"{100 * m[c]:5.1f}%" for c in CLASSES[5:]), flush=True)


for i, (q, sql) in enumerate(todo.items()):
    sh.run(sql)
    t = min(sh.run(sql) for _ in range(2))
    k = max(3, int(1.2 / t) + 1)
    sh.send(" ".join([sql] * k))
    time.sleep(0.04 * k * t)
    lines = subprocess.run([T + "sample-ip", str(-sh.p.pid), f"{0.88 * k * t:.3f}", "4000"], capture_output=True, text=True, check=True).stdout.splitlines()
    sh.wait()
    w = lines[0].split()
    kernel, user, n = float(w[1]), float(w[3]), int(w[5])
    assert lines[0].endswith("lost 0") and n
    count = collections.Counter()
    for l in lines[1:]:
        where, a, c = l.split()
        f = name(where, int(a, 16))
        count[classify(f)] += int(c)
        detail[classify(f), f] += int(c)
    share = kernel / (kernel + user)
    rows.append((q, 1000 * t, share, {c: count[c] / n * (1 - share) for c in CLASSES}))
    line(*rows[-1])
    spent = time.time() - start
    print(f"  {100 * (i + 1) // len(todo)}%, {60 * (i + 1) / spent:.0f} queries a minute, {spent / (i + 1) * (len(todo) - i - 1):.0f} s left", file=sys.stderr, flush=True)
sh.p.stdin.close()
sh.p.wait()
total = sum(r[1] for r in rows)
line("all, by time", total, sum(r[1] * r[2] for r in rows) / total, {c: sum(r[1] * r[3][c] for r in rows) / total for c in CLASSES})
if threads == 1:
    prof = profiled(todo, db)
    print("\nthe join's share, by sampling / by DuckDB's profiler")
    print("  " + "; ".join(f"{q} {100 * sum(v for c, v in m.items() if c not in ('rest', 'group')):.0f}/{100 * prof[q]:.0f}%" for q, _, _, m in rows))
print("\nthe functions behind it (samples)")
for c in CLASSES:
    top = sorted(((k, f) for (d, f), k in detail.items() if d == c), reverse=True)
    print(f"  {c}: " + "; ".join(f"{re.sub(r'duckdb::', '', f)[:90]} {k}" for k, f in top[:12 if c == 'rest' else 5]))
