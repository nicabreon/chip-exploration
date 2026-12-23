# The walker on the board: 64-bit Rocket, DDR3, Linux

## Question

Step 5 in `docs/structured-memory.md` tested the walker in simulation, with an RV32I
core and a DRAM model of our own making. Does the advantage hold on real hardware: a
64-bit core that we did not make, real DDR3, and ordinary Linux?

**Short answer:** yes, for hash table lookups. Handing a freshly built table to the
walker and then doing 2,048 GETs takes 1.76 ms on average, against 8.89 ms for the
best software on the same core: **5.0× faster**, with the same checksum. Without the
handover cost, the GET part is 1.25 ms (7.1×). Beside an out-of-order core
(NaxRiscv) the advantage is the same: 5.4–5.7×. The walker loses if the table changes
more often than about once per 64–128 GETs. This holds for tables up to 8.5 MiB, the
largest tested. For other work: following long chains 2.7–10.0×, summing embedding
rows 2.4–5.4×. With a better way of reading the answers, hashget on a 544 KiB table
becomes 7.2–8.1× on both cores ("Where the time of short work goes").

**Correction.** The first version of this page used a bitstream whose batch mode
answered about one in 1.4 million GETs wrongly. The cause and the fix are in
"The wrong GETs". The numbers below were measured on the fixed bitstream, except
where marked.

All numbers on this page were measured on the board on 21 December 2026, except those
marked as estimates. The raw data is in `results/board-rocket.txt` and
`results/board-nax.txt`.

## The system

| Part | Contents |
| --- | --- |
| FPGA | Artix-7 XC7A200T-1 (Nexys Video), 50 MHz |
| Core | Rocket RV64GC, one core, in-order; 16 KiB non-blocking data cache with 8 MSHRs; no L2 cache; 32-entry data TLB |
| Memory | DDR3 512 MB through LiteDRAM, 8 banks |
| Software | Linux 6.12, Buildroot (musl), all of it in RAM |
| Walker | `rtl/ref/walker.v` with 8 contexts, unchanged except for one output (`d_sub`) |

Rocket, LiteX, and LiteDRAM are other people's open projects. Ours are:
- **`rtl/board/walker_litedram.v`:** the walker registers at 0x13000000, the bridge to
  DRAM, and a meter of the DRAM accesses in flight. That meter is also shown on the
  board's 8 LEDs.
- **`rtl/board/walk_batch.v`:** batch mode. The CPU gives one command for a whole
  array of GETs. This engine reads the keys and bucket numbers from memory, feeds the
  walker, then writes the values back in order, through Rocket's DMA port, which is
  coherent with the cache.
- **`rtl/board/walk_clean.v`:** hands the table to the walker, that is, writes back
  the table lines that are still in the CPU cache (see "Handing the table over").
- **`tools/soc_nexys_walker.py`:** puts everything together in LiteX, plus JTAGBone,
  a path from the PC to the board's memory through the programming cable.

## Workload

hashget from `docs/structured-memory.md`: the same table, keys, and checksum
(`e4a2bc35`), 2,048 GETs. Only the GET part is measured.

The software reference was made as strong as possible:
- **Prefetch:** Rocket has no prefetch instruction. Its replacement is a load to
  register x0, which does not stall the core with a non-blocking cache. This is shown
  to work: consecutive misses fall from 1,346 ns to 584 ns per line when 8 are
  requested at once (`bench/mlp.c`).
- **2 MiB huge pages** (`-hp`): with 4 KiB pages, almost every miss on scattered data
  is also a TLB miss, and that adds about 500–650 ns.

## Results

| 2,048 GETs | GETs only | Handover | Total | Against the best software |
| --- | --- | --- | --- | --- |
| hashget, 4 KiB pages (3 runs) | 11.7 ms | – | 11.7 ms | 0.8× |
| hashget, huge page (3 runs) | 9.3 ms | – | 9.3 ms | 1.0× |
| hashget AMAC, huge page (3 runs) | 10.7 ms | – | 10.7 ms | 0.8× |
| **hashget prefetch, huge page** (best software, 20 runs) | **8.89 ms** (8.49–9.47) | – | **8.89 ms** | 1 |
| walker, one command per GET through registers (5 runs) | 3.63 ms | 0.57 ms | 4.20 ms | 2.1× |
| **walker, batch command** (20 runs) | **1.25 ms** (0.91–1.79) | 0.51 ms (0.39–1.28) | **1.76 ms** (1.32–2.94) | **5.0×** |

The numbers are averages, including Linux interruptions (see below). In the 12 of the
20 batch runs whose GETs were not interrupted, the average is 0.93 ms.

AMAC is the best software in simulation, but on Rocket it loses to plain prefetch.

### Where the speedup comes from

Each time one obstacle was gone, the next one was measured before it was worked on
(measured on the bitstream before the fix; an error that rare does not change the
time):

1. **One command per GET (3.94 ms).** One register write and one register read take
   about 1,020 ns, or 51 cycles. On average the walker has only 1.4 DRAM accesses in
   flight out of the 8 it can handle: it is waiting for the CPU.
2. **Batch command (1.9–2.6 ms).** The CPU leaves the per-GET path. Concurrent
   accesses rise to 2.2–2.9. The limit is now in the DRAM.
3. **One DRAM port per bank (1.53 ms).** The LiteDRAM crossbar allows only one port to
   use one bank at a time, so reads to different banks wait for each other. With
   8 ports, one for each bank:

| Data spread over all banks, chains of 8 nodes | 1 port | 8 ports |
| --- | --- | --- |
| Cycles per read | 10.4 | **4.0** |
| Concurrent accesses (at most 8) | 2.3 | **7.1** |

   The next limit is the number of walker contexts, which is 8.

### Handing the table over

The walker reads DRAM directly, so table lines that are still in the CPU cache and
not yet written must be written back first. Rocket here has no command for that from
an ordinary program.

| Method, 8,192 nodes all just changed | Time | Stale values |
| --- | --- | --- |
| doing nothing (reference: the test is indeed sensitive) | – | about 360 per round |
| reading 1 MiB of other data until the cache is displaced (old method) | 17.7 ms | 0 |
| **walker command (`walk_clean.v`)** | **0.27 ms** | **0 in 700 rounds** |
| the same command, 1–2,048 random nodes changed | 0.42 ms | 0 in 700 rounds |

- **How it works:** reading a line through the coherent DMA port makes the cache write
  that line back. What is expensive is reading the whole table that way. So this
  module watches the CPU's memory port and keeps one bit per line: set when the line
  is read into the cache, cleared when it is written back. Only lines whose bit is set
  are read.
- For hashget that is on average 595 of 9,216 lines, 0.41 ms without interruptions.
  The cache holds only 256 lines; the rest are most probably lines that were once read
  and then dropped without being written, and the module cannot see that.
- **Its limits:** the watched region is 16 MiB and must be set before the table is
  built; outside it every line is read. The memory must answer writes in order, as
  LiteDRAM does.
- **It costs** 564 LUTs and 8 block RAMs. The bits are divided over 8 banks, so
  8 lines that need not be read are checked in one cycle.
- The numbers in this table are from its first version, which watched 2 MiB with one
  bank (376 LUTs, one block RAM). The 16 MiB version: 0.18 ms for 8,192 nodes all
  changed, 0.41 ms for the random ones, 0 stale values in 1,400 rounds.

### Linux interruptions

The batch runs split into about 0.93 ms and 1.7 ms. The cause is the kernel tick:
every 4 ms (250 Hz), the CPU is taken away for 0.5–0.7 ms (`bench/jitter.c`), which is
long because the core runs at only 50 MHz. A 1 ms run is sometimes hit, sometimes not.
So compare the average of many runs, not one short run.

### Size and timing

| Build | LUT | Setup slack |
| --- | --- | --- |
| Rocket only | 38,992 | 0.88 ns |
| + walker, meter, JTAGBone | 41,026 | 1.07 ns |
| + batch command | 42,154 | 0.07 ns |
| + one DRAM port per bank | 42,925 | 0.34 ns |
| + table handover, fix for the wrong GETs | 43,424 | 0.47 ns |
| + 16 MiB watched region | 43,550 | 0.19 ns |
| + row summer | 43,925 | 0.33 ns |

- `walker_litedram` before the row summer was added is 4,185 LUTs, 9.6% of the design
  (after it, 4,587): walker 1,046, batch command 731, handover 564, and the rest is
  the DRAM bridge, registers, and meter. Rocket itself is 35,288. With NaxRiscv:
  36,603 LUTs, slack 1.20 ns.
- In the batch build, the longest path is in Rocket's floating-point divider, not in
  the walker. The ups and downs of the slack come from placement.

## Beside an out-of-order core

An out-of-order core can go on with other instructions while it waits for memory, so
perhaps it does not need a walker. To test that, Rocket was replaced with
[NaxRiscv](https://github.com/SpinalHDL/NaxRiscv) (RV64GC, 2-instruction decode,
ROB 64), on the same board, clock, kernel, program, and walker. What is compared is
**the walker against the best software on the same core**.

| 2,048 GETs, average | Rocket | NaxRiscv, default | NaxRiscv, 8 misses |
| --- | --- | --- | --- |
| plain hashget, huge page (20 runs) | 9.46 ms | 8.52 ms | 8.56 ms |
| best software, prefetch distance tuned (15 runs) | 8.79 ms | 7.75 ms | 7.71 ms |
| walker batch command + handover (20 runs) | 1.61 ms | 1.44 ms | 1.36 ms |
| **Speedup due to the walker** | **5.5×** | **5.4×** | **5.7×** |
| 95% range | 4.8–6.3 | 4.9–6.0 | 5.2–6.3 |

- **The walker's advantage holds.** The difference between the three columns is smaller
  than their uncertainty, so do not read it as "larger on out-of-order".
- **Changing the core speeds up only its software, by 1.13–1.14×.** The suspected
  reason: the address of the next node is known only after the previous node has
  arrived, and out-of-order execution cannot skip over that. This has not yet been
  tested separately.
- **Not because its cache is restricted.** The default NaxRiscv waits for at most 2
  lines at once. Raised to 8 (`fpga/rocket/nax-refill8.scala`), lines that do not
  depend on each other fall from 587 to 424 ns per line (`bench/mlp.c`), but hashget
  hardly changes. On both cores, the coherence hub limits line reads to 4 at once.
- **The prefetch distance was tuned in each configuration** (1–16 GETs ahead; AMAC 2–16
  slots). The best is 2 on Rocket and 3 on NaxRiscv, only 0.5–3% faster than the 4 used
  in the "Results" table. The Rocket numbers here were measured again in the same way,
  so they differ slightly from the 5.0× above.
- **Size:** NaxRiscv 28,412 LUTs (8 misses: 29,170), `walker_litedram` 3,864.

**What had to change in the walker.** NaxRiscv's hub allows the CPU to write to a line
it still holds without reading memory again. `walk_clean.v` recognises dirty lines from
the memory reads, so such a write is not seen and the table can be stale. With the
parameter `UPGRADE = 1`, the bit of a line stays set after it has been cleaned. The
cost: after a small change, the handover takes 1.06 ms, on Rocket 0.44 ms. For hashget
both are about 0.5 ms.

**The check:** 149.7 million GETs on both NaxRiscvs, 0 wrong, and 880 handovers,
0 stale values (without the handover: 17,154 stale values in 40 rounds).
`tools/test-nax-dma.sh` simulates the core on its own with its DMA port.

The raw data is in `results/board-nax.txt`.

## When the walker wins, and when it does not

`bench/sweep.c` repeats hashget for 33 points (table size, chain length, key pattern,
number of GETs per batch), 12 times per point. The software used at each point is the
fastest of five: plain, prefetch 2, 4, or 8 GETs ahead, and AMAC. The speedup includes
the handover of the whole freshly built table, except in the "GETs only" columns or
rows.

The first sweep showed the walker losing badly for tables above 2 MiB, because
`walk_clean.v` at that time watched only 2 MiB and read the rest line by line. After
its region was widened to 16 MiB, that loss was gone.

**Table size** (2 nodes per bucket on average, 2,048 GETs, skewed keys;
2 MiB → 16 MiB):

| Table | Rocket, GETs only | NaxRiscv, GETs only | Rocket | NaxRiscv |
| --- | --- | --- | --- | --- |
| 4 KiB | 2.7× | 3.3× | 2.6× → 2.6× | 3.0× → 3.0× |
| 17 KiB | 3.9× | 5.3× | 3.0× → 3.1× | 3.8× → 4.0× |
| 68 KiB | 4.7× | 6.6× | 4.1× → 4.1× | 5.9× → 5.0× |
| 272 KiB | 6.0× | 8.2× | 4.8× → 5.2× | 5.4× → 6.4× |
| 544 KiB | 6.9× | 8.5× | 4.8× → 5.9× | 5.9× → 6.5× |
| 1.1 MiB | 7.1× | 9.5× | 4.6× → 5.6× | 5.5× → 6.9× |
| 2.1 MiB | 6.6× | 10.7× | 3.2× → 5.5× | 2.9× → 7.4× |
| 4.3 MiB | 8.2× | 10.6× | **0.55×** → 6.0× | **0.45×** → 7.2× |
| 8.5 MiB | 8.7× | 11.4× | **0.23×** → 5.8× | **0.17×** → 6.6× |

| Handover time | Rocket | NaxRiscv |
| --- | --- | --- |
| 544 KiB | 0.31 ms → 0.18 ms | 0.39 ms → 0.25 ms |
| 2.1 MiB | 1.5 ms → 0.24 ms | 1.7 ms → 0.31 ms |
| 4.3 MiB | 14.1 ms → 0.38 ms | 17.0 ms → 0.36 ms |
| 8.5 MiB | 39.1 ms → 0.55 ms | 47.6 ms → 0.55 ms |

**Chain length** (16,384 nodes, 2,048 GETs, 16 MiB region):

| Nodes read per GET | 1.4 | 2.0 | 3.2 | 4.6 | 8.7 | 15 | 29 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Rocket | 3.4× | 4.2× | 5.4× | 8.4× | 9.9× | 12.2× | 12.8× |
| NaxRiscv | 4.6× | 5.5× | 7.0× | 8.4× | 10.6× | 11.6× | 12.1× |

**GETs per batch** (544 KiB table, handed over again before each batch, 16 MiB
region):

| GETs | 16 | 64 | 128 | 256 | 512 | 2,048 |
| --- | --- | --- | --- | --- | --- | --- |
| Rocket | **0.24×** | **0.61×** | 1.4× | 1.8× | 3.8× | 5.9× |
| NaxRiscv | **0.14×** | **0.46×** | 1.3× | 2.6× | 3.8× | 7.8× |
| Rocket, GETs only | 1.5× | 2.9× | 3.3× | 4.4× | 6.0× | 6.8× |

- **With 2,048 GETs per table change, the walker wins at every size** from 4 KiB to
  8.5 MiB: 2.0–12.8×. The longer the chains, the larger the win.
- **The walker loses if the table changes often.** The break-even is between 64 and 128
  GETs per change for a 544 KiB table (with the 2 MiB region: 128–256). For the 4.3 and
  8.5 MiB tables the estimate is 100–190 GETs, previously 4,000–15,000.
- **A table that does not change needs no handover**, so the "GETs only" row applies:
  the walker is ahead from batches of 16 GETs onwards.
- **Small tables that fit in the cache win too**, although the initial guess was that
  they would lose. The CPU needs about 1 us (50 cycles) per GET even when the data is in
  the cache, while the walker works on 8 at once. **This depends strongly on the 50 MHz
  clock:** at a high clock the cache speeds up with it and DRAM does not, so there the
  advantage for small tables is probably gone.
- **The key pattern has little effect:** uniform keys 2.0–8.3×, skewed keys
  2.6–7.4×.
- **Precision:** the same point (544 KiB, 2,048 GETs) was measured three times in each
  configuration, and the results differ by up to 19%. Do not read meaning into
  differences that small in the tables.
- **The check:** all checksums match the PC. Tables above 2 MiB were rebuilt with new
  values and handed over 384 times without a stale value being used. On this 16 MiB
  bitstream `cleandiag` found 0 stale values in 2,800 handovers, and `walkstress`
  0 wrong in 171.6 million GETs.

The full tables: `tools/sweep-table.py`, from `results/board-sweep.txt` (2 MiB,
including NaxRiscv with 8 misses) or `results/board-sweep-16m.txt`.

## Other workloads: embedding and long chains

Hashget is only one kind of work. `bench/sweep.c` now also tests two others, in the same
way: 12 repeats per point, against the fastest software on the same core. Both of these
tables use the better way of reading the answers ("Where the time of short work goes");
the raw data is in `results/board-sweep-read.txt`.

**Embedding** (groups `e` and `f`): summing 16 numbers from one table row, 2,048 random
rows per batch. The old walker could not do this, because it fetches only one value. It
now has a row-summing mode (`SUM = 1` in `rtl/ref/walker.v`), at a cost of about
370 LUTs. The speedup is written without / with the handover:

| Table, uniform rows | Rocket: software → walker | | NaxRiscv | |
| --- | --- | --- | --- | --- |
| 16 KiB | 1.48 → 0.34 us | 4.4× / 3.7× | 0.94 → 0.29 us | 3.2× / 2.4× |
| 256 KiB | 1.62 → 0.34 us | 4.8× / 3.7× | 1.79 → 0.23 us | 7.7× / 5.1× |
| 1 MiB | 1.65 → 0.34 us | 4.9× / 3.9× | 1.85 → 0.22 us | 8.5× / 5.4× |
| 4 MiB | 1.64 → 0.32 us | 5.1× / 3.5× | 1.89 → 0.22 us | 8.6× / 4.2× |
| 8 MiB | 1.83 → 0.35 us | 5.3× / 2.9× | 1.87 → 0.24 us | 7.9× / 3.8× |

**Chains** (groups `l` and `m`): 65,536 nodes of 64 bytes in random order, cut into
several chains; each chain is followed to its last node. Time per node, speedup with the
handover:

| Chains at once | Rocket: software → walker | | NaxRiscv | |
| --- | --- | --- | --- | --- |
| 1 | 1.35 → 0.49 us | 2.7× | 1.46 → 0.49 us | 3.0× |
| 2 | 0.86 → 0.25 us | 3.4× | 0.75 → 0.25 us | 3.0× |
| 4 | 0.80 → 0.13 us | 5.8× | 0.75 → 0.13 us | 5.5× |
| 8 | 0.80 → 0.08 us | 9.8× | 0.75 → 0.08 us | 9.4× |
| 64 | 0.80 → 0.08 us | 9.8× | 0.75 → 0.08 us | 9.4× |
| 1,024 | 0.83 → 0.08 us | 9.9× | 0.78 → 0.08 us | 9.6× |

- **Chains: 2.7–3.4× for one or two chains, 8.2–10.0× from 8 chains onwards.** With one
  chain nothing can be done concurrently, so that 2.7–3.0× comes purely from the shorter
  path to DRAM. The rest comes from 8 traversals at once.
- **Embedding: the advantage is smaller**, 2.8–3.9× on Rocket and 2.4–5.4× on NaxRiscv
  with the handover (without: 3.8–5.8× and 3.2–8.6×). The addresses are known from the
  start, so prefetch works well.
- **Embedding tables rarely change while in use**, so the numbers without the handover
  are closer to real use.
- **The walker has a floor: in the first measurement about 0.5 us per operation on
  Rocket and 0.3 us on NaxRiscv**, whether the work is one embedding row or a chain of
  1.4–4.6 nodes. In simulation, with a faster mock AXI memory, one row takes 5 cycles;
  on the board 14–28 cycles. The reason is in "Where the time of short work goes".
- **The reference software was strengthened.** `mix` is AMAC with fewer checks per node.
  For chains it is the fastest, except for one chain. For hashget it wins on Rocket for
  large tables and long chains, and on NaxRiscv only for long chains. As a result the
  hashget range of the previous section drops slightly: 1.9–11.3×, not 2.0–12.8× (with
  the better way of reading 3.0–11.2×). For the 544 KiB table, the size used in the
  "Results" table, it changes nothing.
- **The check:** 130 points, all checksums match the PC; 171.7 million GETs without a
  wrong one, 2,800 handovers without a stale value.

### Where the time of short work goes

`bench/walkfloor.c` takes one batch of 2,048 GETs apart (without changing the RTL).
Median of 40 repeats, us per GET; embedding 1 MiB and hashget 544 KiB:

| Part | Embedding, Rocket | Embedding, NaxRiscv | Hashget, Rocket | Hashget, NaxRiscv |
| --- | --- | --- | --- | --- |
| Everything, as in `sweep` | 0.45 | 0.31 | 0.48 | 0.36 |
| Walker only, CPU idle | 0.22 | 0.23 | 0.35 | 0.35 |
| Walker only, query list not in the CPU cache | 0.17 | 0.15 | 0.33 | 0.33 |
| CPU only: reading and summing the answers | 0.27 | 0.16 | 0.26 | 0.16 |
| CPU only, answers already in the cache | 0.22 | 0.12 | 0.22 | 0.12 |
| Everything, CPU checks progress per group | 0.42 | 0.24 | 0.42 | 0.36 |
| The same, plus prefetch of the answers | 0.38 | 0.26 | 0.40 | 0.36 |

- **The original suspicion, the CPU's coherent port, is only a small part of it.** A
  query list that is still dirty in the CPU cache adds 0.02–0.08 us. Fetching the key
  list, which is not used for embedding, adds 0.02–0.05 us.
- **On Rocket the CPU itself is as slow as the walker.** Summing the answers for the
  checksum takes 11 cycles per GET even when the data is already in the cache, and 13
  when it is not yet. This is a cost of the test, and the reference software pays it
  too.
- **The two do not overlap enough.** The embedding total on Rocket (0.45 us) is almost
  equal to the sum of the two parts (0.49 us), although it could approach the longer one
  (0.27 us). The way the answers are read also matters: checking progress per group
  lowers it to 0.38–0.42 us on Rocket and from 0.31 to 0.24 us on NaxRiscv. The
  remaining difference on Rocket is not yet explained.
- **For hashget on NaxRiscv it is the walker that limits** (0.35 of 0.36 us), with
  7.3 DRAM reads in flight out of at most 8.

The raw data is in `results/board-floor.txt`.

**The results after the improvement.** `sweep` now reads the answers per group, with or
without prefetch, and uses the faster of the two. The bitstream is the same. Speedup
with the handover, before → after:

| Work | Rocket | NaxRiscv |
| --- | --- | --- |
| Embedding, 16 KiB–8 MiB | 2.1–2.9× → 2.8–3.9× | 1.6–4.5× → 2.4–5.4× |
| Hashget 544 KiB | 5.7–6.1× → 7.3–8.1× | 6.7–7.4× → 7.2–7.7× |
| Hashget, all sizes and chains | 1.9–10.0× → 3.0–10.0× | 2.5–11.3× → 3.2–11.2× |
| Chains, 8 or more | 7.8–9.8× → 8.3–10.0× | 8.2–10.1× → 8.2–9.6× |

Chains do not change because they have only a few answers. A batch of 64 GETs on Rocket
now breaks even (0.99×), previously 0.54×. The tables in "Results" and "When the walker
wins, and when it does not" still use the old way, so their numbers for hashget are
lower than the ones here.

## Tables far larger than any cache

The tables above are at most 8.5 MiB. `bench/sweep.c` built with `-DBIG` uses 32 to
272 MiB and 2^20 operations in one batch, with nine software methods for GETs and eight
for rows (2 repeats per point, which agree within 1.5% for the methods in this table).
Time per operation, best software → walker, 2026-12-22:

| Work | Table | Rocket | | NaxRiscv | |
| --- | --- | --- | --- | --- | --- |
| GET, skewed keys | 34 MiB | 5.87 → 0.37 us | 15.7× / 12.3× | 4.34 → 0.32 us | 13.4× / 9.7× |
| | 272 MiB | 6.66 → 0.38 us | 17.8× / 3.7× | 4.90 → 0.32 us | 15.1× / 2.4× |
| GET, uniform keys | 34 MiB | 4.40 → 0.36 us | 12.2× / 9.5× | 3.33 → 0.27 us | 12.5× / 8.5× |
| | 272 MiB | 5.42 → 0.36 us | 15.0× / 3.0× | 3.69 → 0.27 us | 13.9× / 1.8× |
| Embedding row, uniform | 32 MiB | 2.03 → 0.35 us | 5.8× / 4.6× | 1.88 → 0.24 us | 7.8× / 5.3× |
| | 256 MiB | 2.15 → 0.35 us | 6.1× / 1.3× | 2.00 → 0.24 us | 8.4× / 1.1× |
| Embedding row, skewed | 32 MiB | 2.00 → 0.35 us | 5.7× / 4.5× | 1.62 → 0.24 us | 6.7× / 4.6× |
| | 256 MiB | 2.15 → 0.35 us | 6.1× / 1.3× | 1.97 → 0.24 us | 8.2× / 1.0× |

The first speedup is the operations alone, the second includes handing the table over
once per 2^20 operations.

- **The walker is no slower on a table eight times larger**; the software is, by 6–23%.
- **The handover is the price of a large table.** Beyond the 16 MiB that `walk_clean.v`
  watches, every line is read once: 1.4 s for 256 MiB on Rocket, 1.7 s on NaxRiscv.
  At that size the walker is ahead only after about 0.24–1.0 million operations per
  table change. It suits large tables that rarely change. (A way that takes under a
  millisecond was found later: "A much cheaper handover" below.)
- **Rows use only part of the DRAM's bandwidth:** 64 bytes in 0.35 us is 0.18 GB/s,
  23% of the peak of 0.8 GB/s; beside NaxRiscv 0.27 GB/s, 33%.
- **A PC is far faster in absolute terms.** The same software on one core of a Core
  Ultra 7 255H (DDR5-5600, WSL2), best method, ns per operation: rows uniform 4.2 at
  32 MiB and 8.0 at 256 MiB, skewed 2.5 and 3.9; GETs skewed 12.4 at 34 MiB and 17.1 at
  272 MiB, uniform 11.6 and 21.0. Its best software keeps 32–128 operations going at
  once and is 2.8–4.9 times faster than the plain loop. This shows the scale; it does not
  measure the walker, because the core and the memory differ too.
- **The check:** all 16 checksums on the board and all on the PC equal the host's.

Raw data: `results/board-big.txt`, `results/pc-big.txt`.

## The walker that owns its table (S2)

The handover above is the price of S1: the CPU builds and changes the table, so its
cache must be written back before the walker may read. System S2
(`docs/structured-memory.md`, step 9) avoids it: the walker does the PUTs and DELETEs
too, and the CPU never touches the table. Until now it had only been simulated.

### What was added
- **`rtl/board/kv_litedram.v`:** S2 beside S1 in the same bitstream, with its registers at
  0x13001000. It has eight LiteDRAM ports of its own, one per bank, for reads and writes
  of 16 bytes. The lists of operations and results go through the CPU's coherent DMA
  port, so programs use them as ordinary memory.
- **`rtl/ref/kv_walker.v`:** its request queue is now one memory with one write port, so it
  fits LUT RAM; its behaviour is the same in every cycle (five configurations compared).
  A PUT into a full table is refused and counted, where the simulation used to stop.
- 8 operations at a time and **no cache of its own**: that has only been simulated.

### Workload (`bench/kvstore.c`)
2^20 or 2^23 keys, two per bucket: tables of 34 and 272 MiB. The walker or the software
loads the table with PUTs, then runs mixes of 2^18 operations with 0, 10 or 50% writes
(PUTs and DELETEs), on uniform or skewed keys. Software: a plain loop, prefetching 4
ahead, and 8 or 16 operations interleaved (AMAC). Each run's changes are taken back
afterwards, so every method starts from the same keys and must give the same checksum
as the host build.

### Results
Time per operation in us, best software → S2, mean of 2 runs, 2026-12-22:

| Work | Table | Rocket | | NaxRiscv | |
| --- | --- | --- | --- | --- | --- |
| GETs, uniform keys | 34 MiB | 4.97 → 0.38 | 13.3× | 3.49 → 0.27 | 12.9× |
| | 272 MiB | 5.81 → 0.38 | 15.5× | 3.85 → 0.27 | 14.2× |
| GETs, skewed keys | 34 MiB | 6.51 → 0.38 | 17.1× | 4.44 → 0.33 | 13.5× |
| | 272 MiB | 7.41 → 0.38 | 19.6× | 5.02 → 0.33 | 15.3× |
| 10% writes, uniform | 34 MiB | 5.08 → 0.38 | 13.5× | 3.62 → 0.28 | 12.7× |
| | 272 MiB | 5.91 → 0.38 | 15.5× | 4.00 → 0.29 | 13.9× |
| 10% writes, skewed | 34 MiB | 5.31 → 0.38 | 14.0× | 3.99 → 0.30 | 13.4× |
| | 272 MiB | 6.89 → 0.38 | 18.1× | 4.84 → 0.32 | 15.3× |
| 50% writes, uniform | 34 MiB | 5.32 → 0.40 | 13.2× | 4.02 → 0.35 | 11.6× |
| | 272 MiB | 6.19 → 0.40 | 15.4× | 4.44 → 0.35 | 12.8× |
| 50% writes, skewed | 34 MiB | 5.03 → 0.41 | 12.3× | 4.04 → 0.34 | 11.8× |
| | 272 MiB | 6.67 → 0.40 | 16.5× | 4.85 → 0.36 | 13.6× |
| Loading all keys (PUT) | 34 MiB | 4.51 → 0.45 | 10.1× | 3.58 → 0.44 | 8.2× |
| | 272 MiB | 5.89 → 0.45 | 13.1× | 3.82 → 0.43 | 8.8× |

- **Writes cost S2 little:** with half the operations writes it takes 7–8% longer than for
  GETs alone beside Rocket, 5–28% beside NaxRiscv.
- **No handover.** S1 is about as fast for GETs alone (0.39–0.40 us beside Rocket), but
  after every change of the 272 MiB table `walk_clean.v` needs 1.5 s (1.85 s with
  NaxRiscv). S2 pays once, at the start: 1.8 s (2.1 s) to empty the buckets and write the
  CPU's cache back.
- **The table's size does not matter to S2**; the software is slower on the larger one.

### A much cheaper handover
Measuring this showed that the 1.5–1.9 s are not needed. The CPU's data cache holds only
16 KiB. If the CPU reads several times that much of other memory, everything else is
pushed out of the cache, and changed lines go to DRAM. The time then depends on the
cache, not on the table. Beside NaxRiscv, on a table of 8.5 MiB (`kvstore -c 3 18`): the
CPU changes 128 values, hands over, and S1 looks them up, 100 times:

| Handover | Time | Old values seen |
| --- | --- | --- |
| None (does the check notice?) | – | 7,018 of 12,800 |
| Reading 8 KiB | 0.09 ms | 3,236 |
| Reading 16 KiB | 0.19 ms | 0 |
| Reading 64 KiB | 0.55 ms | 0 |
| Reading 512 KiB | 4.1 ms | 0 |
| `walk_clean.v` | 45 ms | 0 of 384 |

- **A trap:** in the first version the loop read its own pointer from memory in each step,
  and 10–49 old values were left after 16 to 256 KiB. A cache that evicts by pseudo-LRU
  never evicts the neighbour of a line that is in use all the time. The loop must touch
  no other memory.
- **With an L2 it takes much more than the cache's size.** The same check with a 512 KiB
  L2 under the L1: reading 512 KiB leaves 18% of the changed values old, 1 MiB 1.3%,
  2 MiB 1 of 12,800, and 4 MiB (21 ms) none of 25,600.
- **Not proven in general.** It rests on how the cache chooses what to evict. Rocket
  chooses at random, and it has not been tried there. The speedups above and in the
  sections before are with `walk_clean.v`.
- It makes S1 a better opponent for S2: what remains of S2's lead is that it writes, too.

### Two cores
The comparison so far is with one core. The same with two NaxRiscv cores, each with
16 KiB instruction and data caches and up to 8 data misses waited for, and one shared L2
of 512 KiB, all at 50 MHz. The keys are divided between the cores, so the software needs
no locks; both cores give their operations to the same S2. Millions of operations per
second, all cores together, mean of 2 runs, 2026-12-23 ("S2 over 1 core" is with S2 used
by that one core):

| Work | Table | Software, 1 core | Software, 2 cores | S2, used by 2 cores | S2 over 1 core | S2 over 2 cores |
| --- | --- | --- | --- | --- | --- | --- |
| GETs, uniform keys | 34 MiB | 0.31 | 0.58 | 3.85 | 12.4× | 6.7× |
| | 272 MiB | 0.28 | 0.56 | 3.84 | 13.7× | 6.8× |
| GETs, skewed keys | 34 MiB | 0.28 | 0.52 | 3.08 | 11.1× | 5.9× |
| | 272 MiB | 0.23 | 0.45 | 3.06 | 13.4× | 6.8× |
| 10% writes, uniform keys | 34 MiB | 0.30 | 0.56 | 3.65 | 12.0× | 6.5× |
| | 272 MiB | 0.27 | 0.54 | 3.65 | 13.3× | 6.7× |
| 10% writes, skewed keys | 34 MiB | 0.30 | 0.58 | 3.55 | 11.6× | 6.2× |
| | 272 MiB | 0.24 | 0.48 | 3.24 | 13.4× | 6.8× |
| 50% writes, uniform keys | 34 MiB | 0.28 | 0.51 | 3.13 | 11.2× | 6.1× |
| | 272 MiB | 0.25 | 0.49 | 3.12 | 12.3× | 6.3× |
| 50% writes, skewed keys | 34 MiB | 0.30 | 0.60 | 3.25 | 10.6× | 5.4× |
| | 272 MiB | 0.24 | 0.48 | 3.00 | 12.3× | 6.3× |

- **S2's lead halves:** 10.6–13.7× over one core, 5.4–6.8× over two. The software gains
  1.8–2.0× from the second core; S2 gains nothing, because one core already keeps its 8
  operations busy. Its two sets of batch registers let both cores hand in work, but the
  batches run one after another.
- **For its size S2 still does much more:** 14,245 LUT, against 26,100 for one of the two
  cores with its L1 caches.
- **The L2 helps the software little:** the tables are 68 and 544 times as large.
- AMAC is slower than the plain loop here, probably because an out-of-order core already
  waits for several misses at once and AMAC adds instructions.
- The table is handed over by reading 8 MiB of other memory, 41 ms (see above).
  `walk_clean.v` is not enough by itself: a coherent read may be answered by the L2
  without the line going to DRAM.
- S1 alone (GETs) was measured with one core only: as fast as S2.
- **The second core did not start at first.** LiteX's start code loads its jump address
  with a sign, so 0x80000000 became 0xffffffff80000000. `fpga/rocket/litex.patch` has the
  fix.

### More operations at once (simulated)
S2 on the board kept 8 operations under way at first, each waiting for DRAM most of the time.
Would 16 or 32 be faster? `tools/sweep-kv-board.py` simulates the board's S2 on
LiteDRAM's own controller and a model of the board's DDR3, on a table of 2^18 keys.
Millions of operations per second at 50 MHz, 2026-12-23:

| Work | Board, 8 | Simulated, 8 | 16 | 32 | 16, short refresh | 16, short refresh and row wait |
| --- | --- | --- | --- | --- | --- | --- |
| GETs, uniform keys | 3.88 | 3.96 | 5.16 (1.30×) | 5.11 (1.29×) | 5.79 | 6.99 |
| GETs, skewed keys | 3.11 | 3.13 | 4.21 (1.35×) | 4.39 (1.40×) | 4.72 | 5.72 |
| 10% writes, uniform keys | 3.71 | 3.72 | 4.80 (1.29×) | 4.80 (1.29×) | 5.34 | 6.41 |
| 10% writes, skewed keys | 3.80 | 3.64 | 4.70 (1.29×) | 4.73 (1.30×) | 5.21 | 6.20 |
| 50% writes, uniform keys | 3.19 | 3.16 | 3.81 (1.21×) | 3.81 (1.21×) | 4.23 | 5.02 |
| 50% writes, skewed keys | 3.38 | 3.24 | 3.86 (1.19×) | 3.92 (1.21×) | 4.33 | 5.03 |

- **The simulation can be compared with the board:** with 8 operations it is within 5% of
  it in every mix.
- **16 operations bring 19–35%, 32 hardly more.** With 32 only 19 to 25 are under way:
  the rest wait for the list of operations, whose lines come back later as DRAM fills up.
- **The list must keep up.** All columns here have 8 of its lines in flight; the board
  had 4. For 8 operations that changes nothing; 16 gain 3–10% from it (4.73 with 4 lines
  for uniform GETs). The coherent DMA port is a simple model here (a line at least every
  16 cycles); the CPU's own port is in the next section.
- **DRAM is the limit, but not its bandwidth.** With 16 operations S2 uses 35–44%
  of the peak. The time goes to opening rows, about three for each operation, and to
  refresh.
- **LiteDRAM waits longer after a refresh than the chip needs.** A 4 Gb chip needs 260 ns.
  LiteDRAM counts 208 DRAM clocks, which are 260 ns at 800 MHz but 1,040 ns at the board's
  200 MHz: 13% of all time. The right wait gives S2 11–12% more, also with 8 operations.
  It would help the CPU too, so S2's lead may grow less than that.
- **The wait between opening two rows may be too long as well:** 40 ns, where 20 may be
  enough. With both waits short, 16 operations reach 1.5–1.8× the simulated 8 of today
  and 32 up to 2.0×. The chip's data sheet has not been checked for this one, so the last
  column is only what might be possible.

What it costs, in Vivado by itself without the rest of the system (`tools/fpga-kv.sh`):

| Operations | Lines of the list | LUT | Flip-flops | Highest clock |
| --- | --- | --- | --- | --- |
| 8 | 4 | 11,247 | 4,021 | 71 MHz |
| 16 | 8 | 12,894 (+15%) | 4,601 | 72 MHz |
| 32 | 8 | 15,276 (+36%) | 5,781 | 56 MHz |

- **16 is the better size here:** 15% more LUTs for about 20–35% more speed; 32 takes 36%
  more LUTs for almost the same speed.
- **One path was made shorter for this.** A write no longer leaves the request queue in
  the cycle in which it is made; only reads do. That path, from an operation's address to
  the data of the request, held 16 operations at 53 MHz (now 72) and took 14,967 LUTs. The
  simulated speeds stay within 2%.

### More operations at once, on the board
16 operations, 8 lines of the list and the right wait after a refresh (260 ns), beside the
same two NaxRiscv cores with the same caches. Millions of operations per second, all
cores together, mean of 2 runs, 2026-12-23; "before" is the table under "Two cores":

| Work | Table | Software, 1 core | Software, 2 cores | S2, before | S2, now | S2 over 1 core | S2 over 2 cores |
| --- | --- | --- | --- | --- | --- | --- | --- |
| GETs, uniform keys | 34 MiB | 0.34 | 0.63 | 3.85 | 4.63 (1.20×) | 13.6× | 7.3× |
| | 272 MiB | 0.30 | 0.62 | 3.84 | 4.61 (1.20×) | 14.9× | 7.5× |
| GETs, skewed keys | 34 MiB | 0.29 | 0.56 | 3.08 | 4.10 (1.33×) | 13.8× | 7.3× |
| | 272 MiB | 0.24 | 0.50 | 3.06 | 4.05 (1.32×) | 16.5× | 8.1× |
| 10% writes, uniform keys | 34 MiB | 0.33 | 0.62 | 3.65 | 4.31 (1.18×) | 13.1× | 7.0× |
| | 272 MiB | 0.29 | 0.60 | 3.65 | 4.28 (1.17×) | 14.5× | 7.1× |
| 10% writes, skewed keys | 34 MiB | 0.31 | 0.62 | 3.55 | 4.22 (1.19×) | 13.2× | 6.8× |
| | 272 MiB | 0.25 | 0.52 | 3.24 | 4.02 (1.24×) | 15.6× | 7.7× |
| 50% writes, uniform keys | 34 MiB | 0.30 | 0.56 | 3.13 | 3.53 (1.13×) | 11.8× | 6.3× |
| | 272 MiB | 0.27 | 0.54 | 3.12 | 3.53 (1.13×) | 13.0× | 6.6× |
| 50% writes, skewed keys | 34 MiB | 0.32 | 0.64 | 3.25 | 3.61 (1.11×) | 10.9× | 5.6× |
| | 272 MiB | 0.25 | 0.52 | 3.00 | 3.44 (1.15×) | 13.4× | 6.6× |

- **S2 is 1.11–1.33× as fast as before,** and 5.6–8.1× as fast as the best software on
  both cores (before: 5.4–6.8×).
- **The software gains 6–10%,** from the shorter wait after a refresh; nothing else changed
  for it. What the wait and the 16 operations bring S2 has not been measured apart on the
  board; in the simulation they are 11–12% and 19–35%.
- **S2 did not get larger:** 14,252 LUT beside 14,245 before, because of the shorter path.
- The CPU's coherent DMA port took 4 reads at once. `fpga/rocket/nax.patch` and
  `nax-dma8.scala` make it 8: 64 lines in 579–604 cycles in place of 728–774.

**The board stays below the simulation.** On the table of 2^18 keys, one core, millions of
operations per second:

| Work | Simulated, simple port | Simulated behind the CPU | Board | Board, four lines of results at once |
| --- | --- | --- | --- | --- |
| GETs, uniform keys | 5.79 | 5.39 | 4.56 | 3.20 |
| GETs, skewed keys | 4.72 | 4.63 | 4.13 | 2.98 |
| 10% writes, uniform keys | 5.34 | 4.96 | 4.29 | 3.06 |
| 10% writes, skewed keys | 5.21 | 4.69 | 4.35 | 3.09 |
| 50% writes, uniform keys | 4.23 | 3.83 | 3.52 | 2.63 |
| 50% writes, skewed keys | 4.33 | 4.06 | 3.68 | 2.75 |

- "Simple port" is the column with the short refresh above. "Behind the CPU"
  (`tools/sweep-kv-nax.sh`) puts S2 on the DMA port of the generated cores and their L2.
  That explains 15–60% of the gap, depending on the work. The rest is not explained; in
  the simulation the cores only loop, and the L2 is almost empty.

### Writing four lines of results at once: tried and dropped
Behind the CPU a line of results has to be answered before the next one may go. With
four lines on their way at once, each with an id of its own, the simulation gave 6.00
in place of 5.39 million uniform GETs a second. So a second bitstream was made with it.
**On the board it was slower,** by 13–17% with two cores and by 25–30% on the small table
(last column above).

- S2 itself did get faster: 262,144 uniform GETs in 53 ms in place of 56.
- **But the CPU adds up the results, and it fell behind.** Before, the same loop had
  added them all within 1 ms of S2's end; now it was done after 80 ms. Reading further
  behind S2 or looking less often at its counter did not help (80 to 89 ms). The same was seen for work on which S2
  is slower than before, so it is not S2's speed alone. Why the CPU's reading gets so much
  slower is not known.
- The simulation could not show it, because its cores do not read the results. A faster
  part is no gain when the next one cannot keep up.
- Also without the change the CPU is close to its limit: with the results 16,384 behind,
  it needs 77 ms.

All its checksums were right too. Its numbers are in
`results/board-kv3-four-writes.txt`; the change is not in the RTL.

### How it was checked
- `tools/test-kv-board.py`: random operations one by one and in batches against a plain
  key-value model, with models of LiteDRAM's ports and of the lists' memory, in 17
  configurations with 8, 16 and 32 operations at once; all 25 planted faults are noticed.
- In the simulations with 16 and 32 operations every result was compared with the host's.
- On the board all 12 checksums equal the host's beside both cores. A long run of S2 alone
  (`kvstore -s 15 20`), about 72 million operations on each, also gave the host's checksums.
- With two cores: all 24 checksums (one and two cores) equal the host's, also in a long
  run of S2 alone (`kvstore -t 2 -d 8192 -s 15 20`). With 16 operations at once all 36 do,
  with the table of 2^18 keys, and those of the long run too.
- `tools/test-nax-dma.sh`: the generated cores' DMA port with whole lines, 8 reads at once,
  against what the CPU wrote.

### Size
| | LUT | of which S2 | S1 | Setup slack |
| --- | --- | --- | --- | --- |
| Rocket, S1 and S2 | 57,280 | 13,456 | 4,252 | 0.58 ns |
| NaxRiscv, S1 and S2 | 50,217 | 13,080 | 4,206 | 0.97 ns |
| Two NaxRiscv and an L2, S1 and S2 | 79,557 | 14,245 | 4,064 | 0.11 ns |
| The same, S2 with 16 operations at once | 79,693 | 14,252 | 4,035 | 0.07 ns |

S2 is about three times as large as S1. The least slack with two cores is in a core's reset,
not in S2. The design has not been made small. The first two
bitstreams are from before the second set of batch registers, for the second core; with
one set in use every simulation takes the same cycles as before.

### Limits of S2
- **Freed nodes leak.** The walker remembers 1,024 of them; beyond that a deleted node's
  32 bytes are lost until the table is loaded again. In one round of the mixes that was
  about 81,000 nodes on the small table and 96,000 on the large one. Spare room at the
  end of the table took them up. A real store needs a list of free nodes in DRAM.
- **The best software may be a little better than here.** For GETs alone, `bench/sweep.c`
  has methods up to about 11% faster than the best of these four.
- **Given to S2 in batches.** One operation at a time through the registers works in
  simulation; on the board it was not measured. Writing the list of operations is not
  counted, for S2 or for the software, and the software's bucket numbers are given to it.
- **Still physical addresses.** The program finds them itself, as root. The CPU needs none
  for the table's contents, but a driver that hides them has not been written.
- 32-bit keys and values, a table of fixed size, one program at a time.

Raw data: `results/board-kv.txt`, two cores `results/board-kv2.txt`, 16 operations at once
`results/board-kv3.txt`, simulated `results/sim-kv-board.txt`.

## The wrong GETs

The first batch bitstream answered "not there" for 64 of 88.8 million GETs, although
the key was there. Repeated on its own, the same GET was right.
- **Pattern:** the ones recorded were always the first GET of a line of keys (its number
  a multiple of 16), whatever the CPU was doing.
- **Cause:** Vivado put two small buffers in `walk_batch.v` into block RAM. A word read
  exactly while it is being written can come out with its old contents, so the walker
  looked for the wrong key. Vivado warned about it (Synth 8-6430) and we missed it. RTL
  simulation cannot show it.
- **Fix:** those buffers are forced into distributed RAM, and `tools/rocket-soc.sh`
  rejects a bitstream if that warning appears again for the walker part.
- **Evidence:** 154.9 million GETs on the new bitstream in two boots, 0 wrong
  (`bench/walkstress.c`). At the old rate there should have been about 112.

The ordinary checksum tests are too short for this: one round of 27 tests contains only
about 6,000 batch GETs.

## Limits

- **The walker wins only if there are enough GETs** for each table change (see "When the
  walker wins, and when it does not").
- **The table must be contiguous in physical memory** (one huge page, or several in
  sequence), because the walker uses physical addresses. The CPU must not change the
  table while the walker is working.
- **Energy has not yet been measured.** A speedup does not automatically mean a saving:
  the walker reads DRAM more often than the CPU, because it has no cache (a cache for
  it has been tried in simulation only, `docs/structured-memory.md`, step 8).
- **Both cores tested are small and have no L2.** A much larger out-of-order core can
  work on several GETs at once, so the walker's advantage could shrink.
- **Three kinds of workload**, all of our own making: hash tables (all keys present),
  chains, and embedding rows.
- **50 MHz.** What matters is the ratio, not the milliseconds. At a high clock, DRAM is
  further away in cycles and the ratio changes: in simulation the walker's lead falls
  from 2.9× at 1 GHz to 1.1–1.2× at 4 GHz (`docs/structured-memory.md`, step 7), and
  to 2.0–2.3× with a 16 KiB cache of its own (step 8).

## Learned along the way

- **Rocket's 64-bit MMIO bus.** Reading one 32-bit register turned out to read its
  paired register as well. Because reading a walker result removes it from the queue,
  the first program hung the bus. All result accesses are now 64-bit.
- **The time must be read before stopping the counters.** The counters' system call adds
  about 0.7 ms if it is measured along. The `cycles` column in the raw results still
  includes it, so `ns` is the one used.
- **Read the tool's warnings, and test for a long time.** An error of one per 1.4 million
  only shows after tens of millions of GETs, although the warning had been in the log
  since the first build.
- **Check the image that is sent.** The results of 18 December were withdrawn because
  what had been sent turned out to be an old image. Every copy is now compared byte by
  byte.
- **Linux over JTAG.** Over the serial port, sending takes 231 seconds; over JTAG 39
  seconds. Part of the data sent is read back and compared.

## How to repeat it

What is needed outside this repository:
- Vivado on Windows, and LiteX in `~/litex` with `fpga/rocket/litex.patch`
  (LiteX `0795032fc`, LiteDRAM `17c5b51`, litex-boards `9a5961a6`).
- Rocket with a non-blocking cache: rocket-chip `4f19770` with the LiteX changes
  (`update.sh` in pythondata-cpu-rocket) and
  `fpga/rocket/LitexConfig_linuxnb.scala`. The resulting Verilog is copied to
  `generated-src` in pythondata-cpu-rocket.
- Buildroot `a2aacc42` in `~/litex/buildroot`.
- For NaxRiscv: NaxRiscv `9f452d5` in `verilog/ext/NaxRiscv` of
  pythondata-cpu-naxriscv, with SpinalHDL `c3626570` and rvls `db0e5acb` in its
  `ext/`, and Java 17 and `sbt` in PATH.

| Step | Command | Time |
| --- | --- | --- |
| Simulation of the board walker, including 29 planted faults | `tools/test-walker-board.py` | 2 minutes |
| Simulation of S2 for the board, including 25 planted faults | `tools/test-kv-board.py` | half a minute |
| Simulation of S2 with 8, 16 and 32 operations at once on LiteDRAM's controller | `tools/sweep-kv-board.py`, with `--rfc` and `--rfc --rrd` for shorter waits | 1.5 minutes each |
| Size and clock of the same | `tools/fpga-kv.sh` | 18 minutes |
| Simulation of S2 behind the generated NaxRiscv | `tools/sweep-kv-nax.sh`, after its bitstream | 2 minutes |
| Bitstream | `tools/rocket-soc.sh` | ±14 minutes |
| NaxRiscv bitstream | `CPU=naxriscv SOC=nax tools/rocket-soc.sh`; 8 misses: `SOC=nax8` and `CPU_ARGS="--scala-file gen.scala --scala-file $PWD/fpga/rocket/nax-refill8.scala"` | ±10 minutes |
| Simulation of NaxRiscv with its DMA port | `SOC=nax tools/test-nax-dma.sh` | half a minute |
| Linux + programs | `tools/rocket-linux.sh` | 1–2 minutes if it has been built before |
| Boot and test (Windows, from `%TEMP%\litex-rocket`) | `powershell -File board-boot.ps1 -Bit board-clean.bit -Commands cmds.txt` | ±2.5 minutes |
| The same, with NaxRiscv | add `-Images images-nax`, `-Bit board-nax.bit` | ±2.5 minutes |
| Send a small program to the running Linux | `python board-send.py COM3 1000000 console.log -f FILE -c 'COMMAND'` | a few seconds |
| Sweep of size, chains, batches (on the board) | `echo 16 > /proc/sys/vm/nr_hugepages; /root/bench/sweep 12` | 1 minute |
| Embedding and chains (on the board) | `/root/bench/sweep 12 ef`, `/root/bench/sweep 12 lm` | 2 minutes |
| Large tables (on the board) | build with `PROGS=sweepbig tools/build-bench-linux.sh` and send it; `echo 190 > /proc/sys/vm/nr_hugepages` right after boot; `sweepbig 2` | 16 minutes on Rocket, 12 on NaxRiscv |
| S2 against software (on the board) | bitstreams `SOC=kv tools/rocket-soc.sh` and `CPU=naxriscv SOC=naxkv tools/rocket-soc.sh`; build with `PROGS=kvstore tools/build-bench-linux.sh` and send it; 190 huge pages as above; `kvstore -h 2` | 8 minutes on Rocket; `kvstore -s 15 20` 2 minutes. `-h` hands over with `walk_clean.v`, as in the results; without it by reading 512 KiB |
| The same with two cores (on the board) | bitstream `CPU=naxriscv SOC=nax2 CPU_ARGS="--cpu-count 2 --l2-bytes 524288 --l2-ways 8 --scala-file gen.scala --scala-file $PWD/fpga/rocket/nax-refill8.scala" tools/rocket-soc.sh`; boot with `images-nax2` (`tools/rocket-linux.sh`); `kvstore -t 2 -d 8192` and `kvstore -t 1 -d 8192` | 6 minutes each |
| The same, S2 with 16 operations at once | `patch -p1` with `fpga/rocket/nax.patch` in `verilog/ext/NaxRiscv`; `SOC=nax16`, and at the end of `CPU_ARGS` also `--scala-file $PWD/fpga/rocket/nax-dma8.scala --kv-contexts 16 --kv-lines 8`; the rest as above. The wait after a refresh is now 260 ns in every bitstream | 22 minutes for the bitstream |
| Long tests on the board | `/root/bench/walkstress 15`, `/root/bench/cleandiag 700 hp` | 1–2 minutes |

These steps were tried from start to finish on 21 December 2026, except generating
Rocket and setting up LiteX and Buildroot. The bitstream `board-clean.bit` (2 MiB
watched region) and the Linux image were built from these scripts. All 27 tests on the
board gave the right checksum and times on a par with the tables above.

`cmds.txt` need only contain `/root/bench/run.sh`. Only the FPGA configuration memory
and the DDR3 are written. The flash and the SD card are not touched.
