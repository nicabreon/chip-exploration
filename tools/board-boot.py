#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Serial boot for the LiteX BIOS over a COM port.
#  1. answers the SFL magic at once (litex_term on Windows answers too late);
#  2. uploads the images of a boot.json, frames with CRC-16, a window of outstanding frames;
#  3. ends the SFL session, asks the BIOS for the CRC32 of every image in memory ("crc")
#     and compares it with the file's; boots ("boot ADDR") only if all match;
#  4. logs the console; at a login prompt, logs in as root and runs the commands of a file.
# Frame format and CRC-16: litex_term's.
# Run by tools/board-boot.ps1. Env: SFL_JTAG, SFL_END (below), SFL_WINDOW, VIVADO.
# Usage: python board-boot.py PORT BAUD boot.json LOG [COMMANDS_FILE]
import json, os, sys, time, zlib, re
import serial
from litex.tools.litex_term import SFLFrame

MAGIC_REQ = b"sL5DdSMmkekro\n"
MAGIC_ACK = b"z6IHG7cYDID6o\n"
DATA = 251
WINDOW = int(os.environ.get("SFL_WINDOW", "8"))

port, baud, boot_json, log_path = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
cmds = []
if len(sys.argv) > 5:
    cmds = [l.rstrip("\n") for l in open(sys.argv[5]) if l.strip()]
log = open(log_path, "a", buffering=1, encoding="utf-8", errors="replace")
def say(s): log.write(s); log.flush()

with open(boot_json) as f:
    images = json.load(f)
base = os.path.dirname(boot_json)
regions = [(os.path.join(base, k), int(v, 0)) for k, v in images.items()]
jump = regions[-1][1]

s = serial.Serial(port, baud, timeout=0.01)
s.reset_input_buffer()
say(f"[board-boot] {port} {baud}; waiting for the BIOS (sending serialboot too)\n")
s.write(b"\r\nserialboot\r\n")

def wait_for(pattern, timeout):
    buf = b""; end = time.time() + timeout
    while time.time() < end:
        d = s.read(512)
        if d:
            say(d.decode("utf-8", "replace")); buf += d
            m = re.search(pattern, buf)
            if m:
                return m, buf
    return None, buf

m, _ = wait_for(re.escape(MAGIC_REQ), 120)
if not m:
    say("\n[board-boot] no magic request seen\n"); sys.exit(1)
s.write(MAGIC_ACK)

def frame(cmd, payload):
    f = SFLFrame(); f.cmd = cmd; f.payload = payload
    return f.encode()

def read_ack(timeout=5.0):
    end = time.time() + timeout
    while time.time() < end:
        c = s.read(1)
        if c:
            return c
    return b""

total = sum(os.path.getsize(p) for p, _ in regions); sent = 0; t1 = time.time()
next_pct = 5
# SFL_JTAG=NAME: the images go over JTAG instead (jtag-load.tcl plays
# NAME.scan). The BIOS stays in its serial loader meanwhile, kept there by a
# small write to unused memory every 50 ms.
jt = os.environ.get("SFL_JTAG")
if jt:
    import subprocess
    vlog = open("jtag-load.log", "w")
    pr = subprocess.Popen(["cmd.exe", "/c", os.environ.get("VIVADO", r"C:\AMDDesignTools\2026.2\Vivado\bin\vivado.bat"), "-mode", "batch", "-nojournal",
                           "-log", "vivado-load.log", "-source", "jtag-load.tcl", "-tclargs", jt], stdout=subprocess.PIPE, text=True)
    import threading
    def show():
        for l in pr.stdout:
            vlog.write(l); vlog.flush()
            if l.startswith("LOAD") or l.startswith("ERROR"): say("[board-boot] JTAG " + l[:200].rstrip() + "\n")
    th = threading.Thread(target=show); th.start()
    def keep(proc):
        while proc.poll() is None:
            s.write(frame(b"\x01", (0x9f000000).to_bytes(4, "big") + bytes(4)))
            a = read_ack(1.0)
            if a != b"K":
                say(f"[board-boot] keep-alive: reply {a!r}\n")
            time.sleep(0.05)
    keep(pr)
    th.join()
    r = subprocess.Popen([sys.executable, "jtag-load.py", "check", jt], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    keep(r)
    r.stdout, r.stderr = r.communicate()
    say(f"[board-boot] {r.stdout.strip()}{r.stderr.strip()} ({time.time() - t1:.0f} s with Vivado's start)\n")
    if pr.returncode or r.returncode:
        say("[board-boot] bad reply: JTAG load failed\n"); sys.exit(4)
    regions = []
for path, addr in regions:
    data = open(path, "rb").read()
    say(f"\n[board-boot] {os.path.basename(path)} -> 0x{addr:08x} ({len(data)} bytes)\n")
    off = 0; pending = 0
    while off < len(data) or pending:
        while off < len(data) and pending < WINDOW:
            chunk = data[off:off + DATA]
            s.write(frame(b"\x01", (addr + off).to_bytes(4, "big") + chunk))
            off += len(chunk); pending += 1
        a = read_ack()
        if a != b"K":
            say(f"\n[board-boot] bad reply {a!r} near offset {off}\n"); sys.exit(2)
        pending -= 1
        # progress every 5 %: percent, rate, time left
        done_b = sent + off - pending * DATA
        if done_b * 100 >= next_pct * total:
            dt = max(time.time() - t1, 1e-3); rate = done_b / dt
            say(f"[board-boot] progress {next_pct:3d}%  {done_b / 1e6:5.1f}/{total / 1e6:.1f} MB  "
                f"{rate / 1024:5.1f} KiB/s  {dt:4.0f} s, about {(total - done_b) / rate:4.0f} s left\n")
            next_pct += 5
    sent += len(data)
    dt = time.time() - t1
    say(f"[board-boot] done {sent}/{total} bytes, {dt:.0f} s, {sent / dt / 1024:.1f} KiB/s\n")

# SFL_END=jump: end with the SFL jump command (what litex_term does); the BIOS
# jumps at once, so its prompt and the CRC32 check are skipped (each frame
# was CRC-16 checked). Needed when the BIOS goes on to a boot source that
# hangs (SD card) instead of reaching its prompt.
if os.environ.get("SFL_END", "crc") == "jump":
    s.write(frame(b"\x02", jump.to_bytes(4, "big")))
    say(f"[board-boot] jump 0x{jump:08x}: reply {read_ack()!r}\n")
    ok = None
else:
    ok = True
# end the SFL session: the BIOS goes on to its prompt
if ok is not None:
    s.write(frame(b"\x00", b""))
    say(f"[board-boot] abort (end of upload): reply {read_ack()!r}\n")
    m, _ = wait_for(rb"litex[^\n]*> ?$|litex> ", 60)
    if not m:
        s.write(b"\r\n"); m, _ = wait_for(rb"litex[^\n]*> ", 10)
    for path, addr in regions:
        data = open(path, "rb").read()
        want = zlib.crc32(data) & 0xffffffff
        s.write(f"crc 0x{addr:x} {len(data)}\r\n".encode())
        m, _ = wait_for(rb"CRC32: ([0-9a-fA-F]{8})", 120)
        got = int(m.group(1), 16) if m else None
        match = got == want
        ok &= match
        say(f"\n[board-boot] CRC32 {os.path.basename(path)}: file {want:08x}, memory {got if got is None else format(got, '08x')} -> {'OK' if match else 'MISMATCH'}\n")
        wait_for(rb"litex[^\n]*> ", 5)
    if not ok:
        say("[board-boot] not booting: memory differs from the files\n"); sys.exit(3)
    s.write(f"boot 0x{jump:x}\r\n".encode())
    say(f"[board-boot] boot 0x{jump:08x}\n")

# console: log until a login prompt (or 300 s), then run the commands
buf = b""; t2 = time.time(); logged_in = False
while time.time() - t2 < 300:
    d = s.read(1024)
    if d:
        say(d.decode("utf-8", "replace")); buf = (buf + d)[-200:]
        if not logged_in and b"login:" in buf:
            time.sleep(0.5); s.write(b"root\n"); logged_in = True; buf = b""
            time.sleep(3)
            for c in cmds:
                s.write(c.encode() + b"\n"); time.sleep(3)
            t2 = time.time() - 120   # 180 s more for the replies (benchmarks)
say("\n[board-boot] end\n")
