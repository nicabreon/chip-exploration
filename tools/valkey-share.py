#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Where does Valkey's time go? Step 1 of docs/valkey-plan.md.

usage: valkey-share.py [session|cache|limit ...]

Needs two builds of Valkey 9.2.2 in $VALKEY (default ~/downloads/valkey-9.2.2):
valkey-9.2.2/ unchanged and timed/ with the counters of tools/valkey-instrument.py,
and target/valkey/valkeyload (bench/valkeyload.c). For each workload three servers are
filled: the timed one with the large and with a small data set, and the unchanged one
with the large set, to see what the counters cost. Every setting runs REPS times, the
repetitions of all settings one after another, so that a slow moment of the PC does not
fall on one setting. Raw lines go to standard output, progress to standard error.
"""
import os
import subprocess
import sys
import time

V = os.path.expanduser(os.environ.get("VALKEY", "~/downloads/valkey-9.2.2"))
HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LOAD = HERE + "/target/valkey/valkeyload"
CLI = V + "/valkey-9.2.2/src/valkey-cli"
BIG = {"session": 5_000_000, "cache": 1_500_000, "limit": 10_000_000}
SMALL = {"session": 10_000, "cache": 3_000, "limit": 20_000}
REPS = int(os.environ.get("REPS", 3))
SECONDS = os.environ.get("SECONDS_EACH", "1.0")
CONNS, THREADS = "48", "6"


def cli(port, *args):
    return subprocess.run([CLI, "-p", str(port), *args], capture_output=True, text=True, check=True).stdout.strip()


def info(port, name):
    for line in cli(port, "info", "everything").splitlines():
        if line.startswith(name + ":"):
            return line.split(":", 1)[1].strip()
    sys.exit(f"no {name}")


def measure(work):
    servers, ports = [], {}
    try:
        for i, (name, build) in enumerate((("large", "timed"), ("small", "timed"), ("plain", "valkey-9.2.2"))):
            port = ports[name] = 7200 + i
            servers.append(subprocess.Popen(
                [f"{V}/{build}/src/valkey-server", "--port", str(port), "--bind", "127.0.0.1", "--save", "",
                 "--appendonly", "no", "--logfile", "/dev/null", "--dir", "/tmp"], stdout=subprocess.DEVNULL))
        time.sleep(0.5)
        for name, port in ports.items():
            keys = (SMALL if name == "small" else BIG)[work]
            print(f"{work}: filling '{name}' with {keys:,} keys", file=sys.stderr)
            subprocess.run([LOAD, str(port), "load", work, str(keys)], check=True, stdout=subprocess.DEVNULL)
            assert int(cli(port, "dbsize")) == keys
            print(f"D {work} {name} keys {keys} bytes {info(port, 'used_memory')}", flush=True)
        runs = [(n, d, p, io) for io in (1, 4) for p in (1, 16)
                for n, d in (("large", "u"), ("large", "z"), ("small", "u"), ("plain", "u"))]
        t0, total = time.time(), len(runs) * REPS
        for i in range(total):
            name, dist, pipe, io = runs[i % len(runs)]
            port, keys = ports[name], (SMALL if name == "small" else BIG)[work]
            if cli(port, "config", "get", "io-threads").split()[-1] != str(io):
                assert cli(port, "config", "set", "io-threads", str(io)) == "OK"
            args = [LOAD, str(port), "run", work, str(keys), dist, str(pipe), CONNS, THREADS]
            subprocess.run(args + ["0.15"], check=True, stdout=subprocess.DEVNULL)      # warm up
            cli(port, "config", "resetstat")
            out = subprocess.run(args + [SECONDS], check=True, capture_output=True, text=True).stdout.split()
            assert out[2] == "0", "wrong answers"
            vt = info(port, "vt") if name != "plain" else "-"
            print(f"R {work} {name} {dist} P{pipe} io{io} commands {out[0]} seconds {out[1]} p50 {out[3]} p99 {out[4]} vt {vt}", flush=True)
            if i % 10 == 9 or i == total - 1:
                s = time.time() - t0
                print(f"{work}: {100 * (i + 1) // total}%, ETA {s / (i + 1) * (total - i - 1):.0f} s", file=sys.stderr)
    finally:
        for s in servers:
            s.kill()
            s.wait()


for w in sys.argv[1:] or list(BIG):
    measure(w)
