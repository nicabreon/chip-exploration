#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Put cycle counters into a copy of Valkey 9.2.2's sources.

usage: valkey-instrument.py SRC      (SRC: the src folder of the copy)

Every moment of the server's main thread is booked under exactly one heading,
the innermost one entered. An lfence before each reading of the counter makes the
core finish its loads first: without it, much of the wait for DRAM was booked under
what came after the lookup. A turn of the main loop in which no command ran and no
socket was read or written counts as sleep (with I/O threads the main thread spins
while it waits for them). `CONFIG RESETSTAT` clears the counts, `INFO stats`
ends with a line vt:name=cycles/entries,... Other threads are not counted.
"""
import re
import sys

SRC = sys.argv[1].rstrip("/") + "/"

HEADER = r"""/* SPDX-License-Identifier: Apache-2.0 */
/* Where the main thread's time goes; see tools/valkey-instrument.py of chip-exploration. */
#ifndef VT_H
#define VT_H
#include <stdint.h>
#include <x86intrin.h>
enum { VT_OTHER, VT_POLL, VT_SLEEP, VT_READ, VT_WRITE, VT_PARSE, VT_PREFETCH, VT_FIND, VT_REPLY, VT_COMMAND, VT_N };
#define VT_NAMES { "other", "poll", "sleep", "read", "write", "parse", "prefetch", "find", "reply", "command" }
extern __thread int vt_on;
extern uint64_t vt_cycles[VT_N], vt_entries[VT_N], vt_last;
extern int vt_now;
static inline void vt_book(int as) {
    _mm_lfence(); /* wait for the loads before: a miss belongs to who caused it */
    uint64_t t = __rdtsc();
    vt_cycles[as] += t - vt_last;
    vt_last = t;
}
static inline int vt_enter(int c) {
    if (!vt_on) return -1;
    int before = vt_now;
    vt_book(before);
    vt_now = c;
    vt_entries[c]++;
    return before;
}
static inline void vt_leave(int *before) {
    if (*before < 0) return;
    vt_book(vt_now);
    vt_now = *before;
}
/* From here to the end of the block the time belongs to c. */
#define VT(c) __attribute__((cleanup(vt_leave))) int vt_before = vt_enter(c)
#endif
"""


def edit(name, pairs):
    text = open(SRC + name).read()
    for old, new in pairs:
        if text.count(old) != 1:
            sys.exit(f"{name}: {text.count(old)} times: {old[:70]!r}")
        text = text.replace(old, new)
    open(SRC + name, "w").write(text)


def at_start(name, heads, heading):
    """Open a heading at the start of functions given by their first line."""
    edit(name, [(h + " {\n", h + " {\n    VT(" + heading + ");\n") for h in heads])


open(SRC + "vt.h", "w").write(HEADER)

# ae.c is in every program, so the variables live there. A poll that had to
# wait is sleep, not work.
poll = "            numevents = aeApiPoll(eventLoop->apidata, eventLoop->fired, eventLoop->events, eventLoop->setsize, eventLoop->maxfd, tvp);\n"
edit("ae.c", [
    ('#include "ae.h"\n', '#include "ae.h"\n#include "vt.h"\n__thread int vt_on;\n'
     "uint64_t vt_cycles[VT_N], vt_entries[VT_N], vt_last;\nint vt_now;\n"),
    (poll, "            int vt_before = vt_enter(VT_POLL);\n            uint64_t vt_start = vt_last;\n" + poll +
     "            if (vt_before >= 0 && __rdtsc() - vt_start > 20000) vt_now = VT_SLEEP, vt_entries[VT_SLEEP]++;\n"
     "            vt_leave(&vt_before);\n"),
])

turn = "        aeProcessEvents(eventLoop, AE_ALL_EVENTS | AE_CALL_BEFORE_SLEEP | AE_CALL_AFTER_SLEEP);\n"
edit("ae.c", [(turn, "        uint64_t vt_work = vt_entries[VT_COMMAND] + vt_entries[VT_READ] + vt_entries[VT_WRITE], vt_was = vt_cycles[VT_OTHER];\n" + turn +
               "        if (vt_on) vt_book(vt_now);\n"
               "        if (vt_on && vt_cycles[VT_OTHER] > vt_was && vt_work == vt_entries[VT_COMMAND] + vt_entries[VT_READ] + vt_entries[VT_WRITE])\n"
               "            vt_cycles[VT_SLEEP] += vt_cycles[VT_OTHER] - vt_was, vt_cycles[VT_OTHER] = vt_was;\n")])

text = open(SRC + "kvstore.c").read()
text = text.replace('#include "kvstore.h"\n', '#include "kvstore.h"\n#include "vt.h"\n', 1)
n = 0
for f in ("Find", "FindRef", "Add", "FindPositionForInsert", "InsertAtPosition", "TwoPhasePopFindRef",
          "TwoPhasePopDelete", "Pop", "Delete"):
    text, k = re.subn(r"^([a-z]+ \**kvstoreHashtable" + f + r"\([^\n]*\) \{\n)", r"\1    VT(VT_FIND);\n", text, flags=re.M)
    n += k
assert n == 9, n
open(SRC + "kvstore.c", "w").write(text)

edit("socket.c", [
    ("    int ret = write(conn->fd, data, data_len);\n", "    VT(VT_WRITE);\n    int ret = write(conn->fd, data, data_len);\n"),
    ("    int ret = writev(conn->fd, iov, iovcnt);\n", "    VT(VT_WRITE);\n    int ret = writev(conn->fd, iov, iovcnt);\n"),
    ("    int ret = read(conn->fd, buf, buf_len);\n", "    VT(VT_READ);\n    int ret = read(conn->fd, buf, buf_len);\n"),
])
edit("server.h", [('#include "ae.h"', '#include "vt.h"\n#include "ae.h"')])
once = "    if (c->read_flags & READ_FLAGS_PREFETCHED) return;\n    c->read_flags |= READ_FLAGS_PREFETCHED;\n"
edit("networking.c", [(once, once + "    VT(VT_PREFETCH);\n")])
at_start("networking.c", ["void parseInputBuffer(client *c)"], "VT_PARSE")
at_start("networking.c", ["void addReplyBulk(client *c, robj *obj)"], "VT_REPLY")
at_start("memory_prefetch.c", ["static void prefetchCommands(void)"], "VT_PREFETCH")
at_start("server.c", ["void call(client *c, int flags)"], "VT_COMMAND")

server = open(SRC + "server.c").read()
main = re.search(r"^int main\(int argc, char \*\*argv\) \{\n|^__attribute__\(\(weak\)\) int main\(int argc, char \*\*argv\) \{\n", server, re.M)
stats = re.search(r"^void resetServerStats\(void\) \{\n", server, re.M)
info = server.index("total_connections_received:")
end = server.index("\n    }\n", info)
parts = [(end + 1, '        static const char *vt_names[] = VT_NAMES;\n        info = sdscat(info, "vt:");\n'
          '        for (int i = 0; i < VT_N; i++)\n            info = sdscatprintf(info, "%s%s=%llu/%llu", i ? "," : "", vt_names[i],\n'
          '                                (unsigned long long)vt_cycles[i], (unsigned long long)vt_entries[i]);\n'
          '        info = sdscat(info, "\\r\\n");\n'),
         (stats.end(), "    memset(vt_cycles, 0, sizeof(vt_cycles)), memset(vt_entries, 0, sizeof(vt_entries)), vt_last = __rdtsc();\n"),
         (main.end(), "    vt_on = 1, vt_last = __rdtsc();\n")]
for where, what in sorted(parts, reverse=True):
    server = server[:where] + what + server[where:]
open(SRC + "server.c", "w").write(server)
print("instrumented")
