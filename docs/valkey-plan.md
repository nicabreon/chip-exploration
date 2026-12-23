# Plan: does the walker help a real program?

**Status (2026-12-23): step 1 is done. S2 as planned below would make Valkey at most
1.07–1.24× as fast, so steps 2 to 4 are not started; see the result of step 1.**

Every speedup in this repository so far comes from programs written here. The question
now is whether a program that people really use gets faster when S2, the walker that
owns its hash table (`docs/walker-board.md`), does its lookups.

The program is **Valkey 9.2.2**, a fork of Redis under the BSD 3-clause licence. It is a
strong opponent: it already prefetches the keys of several commands at once, and packs
its hash table into 64-byte buckets. Clients would not change; only the server would.

## What could kill the idea

S2 speeds up finding the key, not the network, reading the command or sending the value.
If finding keys takes a share *f* of the server's time, the server can become at most
1 / (1 − *f*) times as fast, however fast the walker is:

| Share *f* | 10% | 20% | 30% | 50% |
| --- | --- | --- | --- | --- |
| Best possible speedup | 1.11× | 1.25× | 1.43× | 2.0× |

If the walker makes that part *k* times as fast, the server becomes
1 / (1 − *f* + *f* / *k*) times as fast. The gates below fit together this way: a share of
30% done 3 times as fast gives 1.25×, just above the 1.2× asked for in the end.

So the share is measured first, before anything is built.

## The data

What is known about caches in production (these ran Memcached or its relatives; no such
survey of Redis was found):

| | Figure | Source |
| --- | --- | --- |
| Key | mean below 38 bytes in half of the clusters, below 50 in about 85% | Twitter [1] |
| Value | median of the clusters' means about 230 bytes, range 10 bytes to 10 KB | Twitter [1] |
| Response | median 135 bytes, mean 954 bytes | Facebook [2] |
| Writes | above 30% of the operations in more than 35% of the clusters | Twitter [1] |
| Lifetime | mean of at most 12 hours in 66% of the clusters | Twitter [1] |
| Popularity | Zipf, exponent mostly 1 to 2.5; median about 0.9 where writes are many | Twitter [1] |

The three workloads. The sizes and mixes are choices made here within those ranges:

| Workload | Key | Value | Reads / writes |
| --- | --- | --- | --- |
| Login sessions | `session:` + UUID, 44 bytes | JSON, about 200 bytes | 90 / 10 |
| Database cache | UUID, 36 bytes | JSON, about 1 KB | 97 / 3 |
| Rate limiter | prefix + UUID | a counter (`INCR`) | 50 / 50 |

Every key gets a lifetime. Keys are drawn uniformly and with a Zipf exponent of 1.0.
Uniform keys favour the walker, skewed ones the CPU's caches; both are reported.

## Steps and gates

Each step runs only if the one before it passed. The limits are proposals.

### 1. Where does Valkey's time go? (PC, Valkey unchanged)

- Data far larger than the 24 MiB L3 cache, and the same commands on data that fits in
  it. The difference shows what waiting for memory costs.
- Cycle counters around the parts of a command: reading it, prefetching and finding the
  key, touching the value, answering, the socket.
- One command at a time and pipelines of 16; Valkey's own prefetching on.
- The load generator on other cores than the server. Every setting several times, with
  the spread reported.

**Gate:** finding the key takes at least 30% of the server's time (at most 1.43×) in at
least one of the three workloads. Otherwise Valkey is the wrong program: write that
down, and measure one that searches more, such as a database's hash join.

The PC is the favourable case. On the board the CPU runs at 50 MHz, so DRAM is near in
clock cycles and the share is probably smaller. It is therefore measured again on the
board, with Valkey unchanged, before step 3.

#### Result (measured on the PC, 2026-12-23)

Intel Core Ultra 7 255H under WSL2, Valkey 9.2.2 built with `-O3`, network over loopback,
48 connections, every answer checked. Data: 5 million sessions (1.4 GiB, JSON of about 190
bytes), 1.5 million cache entries (1.6 GiB, about 930 bytes), 10 million counters (1.0
GiB). Shares of the main thread's time in the **unchanged** server, found by sampling
(`tools/valkey-sample.py`), uniform keys:

| Workload | Commands at once, I/O threads | Kernel (network) | Hash and table | Entry | Finding the key | Value prefetched | Limit for S2 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Sessions | 1, none | 62% | 8% | 12% | 20% | 0% | 1.09× |
| Sessions | 16, none | 30% | 9% | 11% | 20% | 3% | 1.10× |
| Sessions | 16, `io-threads 4` | 0% | 13% | 16% | 29% | 8% | 1.15× |
| Cache | 1, none | 60% | 7% | 11% | 18% | 0% | 1.07× |
| Cache | 16, none | 32% | 7% | 10% | 17% | 4% | 1.08× |
| Cache | 16, `io-threads 4` | 0% | 10% | 13% | 23% | 11% | 1.11× |
| Limiter | 1, none | 62% | 11% | 13% | 23% | 0% | 1.12× |
| Limiter | 16, none | 33% | 12% | 14% | 26% | 0% | 1.13× |
| Limiter | 16, `io-threads 4` | 1% | 19% | 21% | 40% | 0% | 1.23× |

"Hash and table" is what S2 would take over. "Entry" is bringing the entry into the CPU's
cache and comparing the key; the CPU needs the entry anyway, for the value and lifetime.
"Limit" is the server's speedup if S2 took no time at all. Skewed keys give nearly the same
shares with 16 commands and four I/O threads (S2's limit 1.15–1.24×).

**The gate is passed to the letter, and it was the wrong gate.** Finding the key takes 40%
in the limiter, above the 30% asked for. But the gate counted the entry, which S2 as
planned leaves to the CPU. What is left for S2 is 7–19%. With S2 three times as fast as the
software, the best case becomes 1.15×, below the 1.2× that step 4 asks for.

What we read from it:

- **One command at a time, the network is the cost:** about 60% of the time is in the
  kernel. No walker helps there.
- **Valkey's own work has paid off.** With its table of 64-byte buckets, most of the wait
  for memory is no longer the table but the entry and the value: 23–25% of the time against
  10–13% for hash and table (sessions and cache, 16 commands, four I/O threads).
- **A walker that also brought the entry and the value into the CPU's cache** would have
  35–40% of the time to work on (limits 1.5–1.7×, with I/O threads and 16 commands). That is
  another design than S2, and it was not simulated.
- **Huge pages alone give about as much as S2 could.** With 2 MiB pages from the allocator,
  the unchanged server is 13% faster, without I/O threads and with four
  (`tools/valkey-hugepages.sh`; medians of three; 14% and 11% in an earlier run). Any comparison must use them.

How far to trust it: a second method, cycle counters inside the server
(`tools/valkey-share.py`), agrees where the two can be compared. Finding the key and
prefetching the value together, sessions and cache: 19–35% there and 18–37% here, within 4
points for each setting. The limiter with four I/O threads differs more. With 16 commands
it is 47% (43–47%) against 40%; the counters slow the server by 25% there. With one it is
30% against 24%; the counters leave out the time spent spinning, the samples do not. A first version of the
counters did not wait for loads to finish and showed 6% where 21% is right.

Limits: one PC, under a virtual machine, which makes page walks dearer (that favours huge
pages and puts more on the prefetches); loopback in place of a network card; every key
exists; commands of one kind in fixed proportions. Energy was not measured.

**Next, as the gate says for this case:** measure a program that searches more, such as a
database's hash join, with the same sampler and before building anything. Here the gate is
the share S2 itself would take over: at least 40%. **Done:** 44–64% in pure joins, 12–16%
in the TPC-H queries, so not passed ([hashjoin-share.md](hashjoin-share.md)).

### 2. Is S2 fast enough in small batches? (board, today's bitstream)

All results so far are for long batches. A server has only the commands that wait at
that moment. Measure S2 with 1, 2, 4, 8 and 16 operations given at once.

**Gate:** at 16 operations, S2 with the cost of starting it and reading its answers is at
least 3× as fast as the best software here.

This is also where the unexplained result belongs: four result lines at once were faster
in simulation and slower on the board (`docs/walker-board.md`). A simulation in which
the CPU reads the results should come first.

### 3. What S2 lacks (RTL, simulation)

| Missing | Proposal |
| --- | --- |
| Keys are 32 bits | a 128-bit keyed hash of the key's text. With the entry's number and the link that is 24 bytes, so it fits today's 32-byte node. The CPU still compares the text when it reads the value |
| Freed nodes are lost beyond 1,024 | a list of free nodes in DRAM. Needed: short-lived data is deleted and replaced all the time |
| A program needs root and physical addresses | a small Linux driver that hands out the table's memory and the registers |

Kept as limits at first: a table of fixed size, one server per walker, and no way to
list all keys (`SCAN`, eviction by sampling), which stays with the CPU.

**Gate:** the existing tests and planted faults still pass, extended to the wider keys
and the free list, and the design meets 50 MHz on the FPGA.

### 4. Valkey with S2 (board)

S2 answers with the number of an entry; the value stays in ordinary memory. S2 does not
speed up reading it: a value of 230 bytes takes about four more cache lines.

- **Opponent:** Valkey 9.2.2 unchanged, on the same bitstream, at its best setting.
- **Reported:** commands per second, median and 99th-percentile latency, for all three
  workloads, including those where S2 loses.
- **Correct:** every answer is compared with that of the unchanged server.

**Success:** at least 1.2× the commands per second in one workload, and none slower than
0.95×.

### 5. Energy

Faster is not the same as more efficient. Energy per command, for both servers. It waits
for the owner's word, like the other energy measurements.

## Sources

1. J. Yang, Y. Yue, K. V. Rashmi, "A large scale analysis of hundreds of in-memory cache
   clusters at Twitter", OSDI 2020, sections 4.3 to 4.6.
   <https://www.usenix.org/conference/osdi20/presentation/yang>
2. R. Nishtala et al., "Scaling Memcache at Facebook", NSDI 2013, response sizes.
3. Valkey's descriptions of its prefetching and its hash table:
   <https://valkey.io/blog/unlock-one-million-rps-part2/>,
   <https://valkey.io/blog/new-hash-table/>
