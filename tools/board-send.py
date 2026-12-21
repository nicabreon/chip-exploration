#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Send programs to the board's running Linux over the serial console and run
# commands there: seconds instead of a new image and a 4-minute upload.
# Usage: board-send.py PORT BAUD LOG [-f FILE]... [-c COMMAND]...
# A file goes to /root/bench/NAME as gzip + base64 and its MD5 is checked; then the
# commands run in order. Needs pyserial and a shell prompt on the console.
import argparse, base64, gzip, hashlib, os, re, sys, time
import serial

ap = argparse.ArgumentParser()
ap.add_argument("port"); ap.add_argument("baud", type=int); ap.add_argument("log")
ap.add_argument("-f", action="append", default=[]); ap.add_argument("-c", action="append", default=[])
ap.add_argument("-t", type=float, default=60, help="seconds to wait for a command")
a = ap.parse_args()
s = serial.Serial(a.port, a.baud, timeout=0.02)
log = open(a.log, "a", encoding="utf-8", errors="replace")
n = 0

def run(cmd, timeout):
    """run a command, return its output (up to a marker with the exit status)"""
    global n
    n += 1
    # the echoed command holds "@@$n", only the output holds the number
    s.write(("%s; echo @@%d:$?@@\n" % (cmd, n)).encode())
    buf, end = "", time.time() + timeout
    while time.time() < end:
        d = s.read(4096).decode("utf-8", "replace")
        buf += d; log.write(d); log.flush()
        m = re.search(r"@@%d:(\d+)@@" % n, buf)
        if m:
            return int(m.group(1)), buf[:m.start()].replace("\r", "")
    sys.exit("no answer to: %s\n%s" % (cmd[:80], buf[-300:]))

s.reset_input_buffer()
s.write(b"\x03\n"); time.sleep(0.3); s.read(65536)
run("stty -echo", 5)
try:
    for f in a.f:
        data = open(f, "rb").read()
        name = "/root/bench/" + os.path.basename(f)
        b = base64.b64encode(gzip.compress(data, 9)).decode()
        run("rm -f /tmp/in.b64", 5)
        t = time.time()
        step = 1500                      # below the UART's 2048-byte FIFO, a reply after each
        for i in range(0, len(b), step):
            part = b[i:i + step]
            if run("echo '%s' >>/tmp/in.b64" % part, 10)[0]:
                sys.exit("write failed")
            pct = (i + len(part)) * 100 // len(b)
            if pct // 25 != i * 100 // len(b) // 25:
                print("%s %d%% %.1f s" % (os.path.basename(f), pct, time.time() - t), flush=True)
        st, out = run("base64 -d /tmp/in.b64 | gunzip >%s && chmod +x %s && md5sum %s" % (name, name, name), 20)
        if hashlib.md5(data).hexdigest() not in out:
            sys.exit("%s: MD5 differs: %s" % (name, out[-200:]))
        print("%s sent, MD5 ok" % name)
    for c in a.c:
        st, out = run(c, a.t)
        print("$ %s\n%s(exit %d)" % (c, out.lstrip("\n"), st), flush=True)
finally:
    s.write(b"stty echo\n"); time.sleep(0.1)
