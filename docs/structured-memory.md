# Memory that knows data structures

This stage tests one concept: **memory that knows its own data structures and
streams data to the CPU, compared with an ordinary system (CPU + cache + DRAM).**
The idea was popularised by Blueshift Memory under the name "Cambridge
Architecture". Their internal design is not published, so what is tested here is our
own version, measured with the same flow as the earlier stages.

This stage replaces the old "stage 7 gate". The concept is the same, now without
cells: development of the cell was stopped after stage 6.

## The hypothesis and how it fails

With the same core, clock, DRAM and total SRAM, a system with a **walker** completes
memory-bound workloads faster (cycles per lookup) and more economically (pJ per
lookup, including DRAM) than an ordinary system that has been optimised as well as
possible. The walker is an engine close to the DRAM that is given a description of
the data structure, and then fetches the data by itself, in sequence and level by
level.

This hypothesis **fails** if:
- an ordinary system helped by a non-blocking cache and software prefetch comes
  close to its results; or
- the chip area for the walker turns out to be more useful as extra cache.

## Three systems

| System | Contents | Purpose |
| --- | --- | --- |
| S0 | RV32I core + 16 KiB D cache (blocking) + DRAM | picture of an ordinary simple CPU |
| S0+ | S0 + non-blocking cache + software prefetch | strong reference; without it the results are not honest |
| S1 | RV32I core + walker + scratchpad + DRAM | the "memory that understands structure" concept |

A fourth, S2, came later (step 9): its walker owns the table and writes it too.

## Workloads

The data is much larger than the cache. The inputs (indices, keys) are made before
the measured region and kept in on-chip SRAM. Everything is checked against a host
checksum.
- **chase** (`bench/chase.c`): pointer chasing through one random cycle, 16,384 nodes
  × 64 bytes = 1 MiB. The calibration case and the hardest case for the walker.
- **embed** (`bench/embed.c`): a table of 16,384 rows × 16 32-bit values (1 MiB);
  4,096 lookups of random rows, each row summed (sum pooling).
- **hashget** (`bench/hashget.c`): a Redis-style hash table, 8,192 buckets and
  16,384 nodes of 32 bytes (load factor 2, chained). 2,048 GETs with skewed
  keys: rank r has a probability of about 1/r, similar to Zipf s = 1.

The `-pf` version of the same program (`-DPREFETCH`) carries prefetch hints.
That is what S0+ runs.

## Step 1: S0 and the DRAM model (done)

### The parts
- **Core:** `rtl/ref/rv32_core.v`, not changed in the slightest.
  - While the cache waits for DRAM, the clock of the core and its instruction port
    are stopped by a clock gate (latch) outside the core, as in a real chip.
  - The first attempt used a "hold" port inside the core. That gave the same
    simulation results, but the core's netlist changed (+64 cells even with HOLD=0),
    so it was abandoned to keep all the stage 6 numbers valid.
- **Data cache:** `rtl/ref/dcache.v`.
  - 16 KiB, direct-mapped (one tag comparator, no way selection), 64-byte
    lines.
  - Write-back, write-allocate. In step 1 fully blocking; since step 2 it
    has MSHRs (see below).
  - Addresses with bit 31 = 1 are DRAM and are cached. Other addresses go straight to
    the 64 KiB on-chip SRAM as before (code, stack, small data).
  - The tag and data arrays use `rtl/ref/sram_line.v`. This is a behavioural model
    that is not synthesised; its energy is counted per access at CACTI prices, the
    same as the other SRAMs in this repository.
- **DRAM:** `tb/dram_model.v`.
  - 8 banks, 8 KiB rows, open-page policy.
  - End-to-end latency (controller, PHY, device): row hit `T_HIT` = 60
    cycles, row miss `T_MISS` = 100 cycles. At 1 GHz that is 60 and 100 ns,
    common figures for a loaded DDR4 system. Both are parameters, so a sensitivity
    test only needs the numbers changed.
  - Writes are posted.
  - Records the number of reads, writes, row activations and row hits. DRAM energy
    will later be computed per event from these numbers.
- **Testbench:** `tb/tb_rv32_dram.v`.
  - A store to 0x10004 marks the start of the measured region, so that the phase that
    builds the data is not counted.
  - Prints two lines: the whole run and the measured region only.
- **Test:** `tools/test-dram.sh`.

### Checks
- sort, hash and parse (their data is in on-chip SRAM) give checksums and cycle
  counts **exactly the same** as the bare core: 85093, 54843, 208708. So the cache
  and the clock gate add nothing when they are not used.
- chase matches the host checksum (`a0db641a`); embed (`466fb36c`) and
  hashget (`e4a2bc35` since step 3) do too, with and without prefetch.

### Calibration: chase

The numbers below are from the step 2 model (DRAM with many requests); the results
of the step 1 model differ by only <0.1%.

| Quantity | Value |
| --- | --- |
| cycles in the measured region | 1,827,449, which is **111.5 per step** |
| instructions per step | 10.0 |
| cache misses | 16,377 (almost one per step; the second load in the same line hits) |
| cycles waiting for DRAM | 1,630,836, which is **99.6 per miss = 89% of the time** |
| cycles the core works | 196,613, which is 12 per step |
| DRAM row hits | 1,138 of 16,633 accesses (6.8%) |

- **Passed:** time ≈ N × latency. The expected average read latency is
  0.932 × 100 + 0.068 × 60 ≈ 97.3 cycles. With 2 cycles for the cache's state
  machine and a few write-backs added, the result is 99.6.
- The 6.8% row hits agree with the estimate for random access. 1 MiB is spread over
  8 banks × 16 rows, so the chance that the same row is still open is ≈ 1/16.
- **89% of S0's time goes to waiting for DRAM.** This is in line with the claim
  "71–73% of cycles wasted" in Blueshift's post, and worse because pointer chasing
  is the heaviest case.

## Step 2: S0+ and two more workloads (done)

### What was added
- **DRAM serves many requests at once** (`tb/dram_model.v`).
  - Each read carries an id that comes back with its data, so the order of completion
    can be random.
  - A bank is busy for `T_RC` = 45 cycles after a row activation, 4 cycles after a row
    hit.
  - The data bus carries one line per 4 cycles (16 GB/s at 1 GHz, one channel of
    DDR4-2133).
  - Writes are posted: accepted immediately, but they still use a bank and a bus slot.
  - With one request at a time, it behaves the same as the step 1 model.
- **Cache with MSHRs and prefetch hints** (`rtl/ref/dcache.v`).
  - Up to 8 lines at once in flight from DRAM (8 MSHRs).
  - A prefetch hint is a load from address `0xC0000000 | a`. This is equivalent to
    the `prefetch.r` instruction of the RISC-V Zicbop extension, without changing the
    core. If line a is not there and has not been requested, the cache sends a request
    without holding the core. If the MSHRs are full, the hint is dropped.
  - An ordinary miss still holds the core (an in-order core cannot go on without its
    data), but if the line has already been requested through a prefetch, it only has
    to wait for the remaining time.
  - An arriving line needs two cycles. In the first cycle (F1), the core clock
    stops for one cycle so that the read port is free to read the line that will be
    replaced. In the second cycle (F2), the new line is written, and the old line is
    sent to DRAM if it is dirty.
- **S0 and S0+ use the same hardware.** Only the program differs: S0+
  runs the `-pf` version.
  - embed: prefetches the row for lookup q+4.
  - hashget: two-level software pipelining. The bucket of query q+8 is prefetched.
    The bucket of query q+4 (which should already be in the cache) is read, then its
    first node is prefetched. Nodes further along the chain cannot be requested
    earlier.

### Results (measured region, T_MISS 100, T_HIT 60, 8 MSHRs)

| Program | System | Cycles per operation | Instructions per operation | Waiting for DRAM | DRAM reads per operation |
| --- | --- | --- | --- | --- | --- |
| chase | S0 | 111.5 | 10.0 | 89% | 1.00 |
| chase | S0+ (prefetch or AMAC) | not applicable: same as S0 | | | |
| embed | S0 | 205.1 | 75.0 | 48% | 0.98 |
| embed | S0+ (prefetch) | **118.2** (1.73× faster) | 82.0 | 3% | 1.01 |
| embed | S0+ (AMAC, step 3) | 132.6 (1.55× faster) | 91.4 | 4% | 1.03 |
| hashget | S0 | 260.8 | 42.1 | 79% | 2.19 |
| hashget | S0+ (2-level prefetch) | **198.9** (1.31× faster) | 59.0 | 63% | 2.40 |
| hashget | S0+ (AMAC, step 3) | **159.7** (1.63× faster) | 125.4 | 7% | 2.29 |

An operation is a step (chase), a lookup (embed) or a GET (hashget). The raw data
is in `results/dram-s0.txt`. The hashget numbers here are from step 3, after
its checksum was changed so that it does not depend on the order in which GETs finish
(AMAC finishes GETs out of order). That change added 4 instructions per GET
compared with the step 2 numbers (38.1 → 42.1); the ranking stays the same.

### What this means for S1
- **embed:** with prefetch, the waiting almost disappears (3%). What remains is
  the core's work: 82 instructions to add up 16 numbers, with a CPI of 1.4. S1
  will not win here just by hiding latency. It has to
  cut the instructions. This returns to the other half of our thesis: the cost of
  choosing per instruction. A walker that streams rows into vector lanes or a loop
  engine is the right form.
- **hashget:** even with prefetching, 63% of the time is still waiting, because the
  address of the second and later nodes in a chain is only known after the previous
  node has arrived. This is where the walker has the most room:
  following many chains at once close to the DRAM. The upper bound is roughly
  2.8× over S0+ if all the waiting disappears.
- **chase:** nothing helps S0+. The walker can only win through
  a shorter latency per hop, because it sits close to the DRAM.

### Limits of S0+ that still need testing before drawing conclusions
- The two-level hashget prefetch is still simple. Step 3 tests a stronger
  technique (AMAC).
- The prefetch distances (4 and 8) have not been tuned yet. The 8 MSHRs have not been
  varied yet.
- There are no energy numbers yet. The prefetch instructions in S0+ add instructions:
  9% for embed, 40% for the two-level hashget.

## Step 3: AMAC, the strongest S0+ for hashget (done)

### What it is
AMAC (Kocberber et al., VLDB 2015) runs G = 8 GETs at once (as many as the
cache has MSHRs), each as a small state machine.
- Each slot requests (prefetches) its next bucket or node, then gives
  the turn to another slot.
- When its turn comes back, the line should already be in the cache. In this way
  the second and later nodes in the chain are hidden too.
- This is the best known software method for traversing chained
  structures on an ordinary CPU. The code is in `bench/hashget.c` with `-DAMAC`,
  run as `hashget-amac`.

### Results
They are in the step 2 table: **159.7 cycles per GET, 1.63× faster than S0,
with only 7% left waiting for DRAM.**

For completeness, an AMAC version of embed was also made (`embed-amac`, 8 slots).
The result is 132.6 cycles per lookup, **slower than ordinary prefetch**
(118.2). Ordinary prefetch already hides almost all the waiting, so AMAC
only adds slot bookkeeping (91.4 vs 82.0 instructions). AMAC is useful when
the next address depends on data (the hashget chain), not when the address
is already known from the start (embed).

chase has neither a prefetch nor an AMAC version, and not because it has not been
tried. The program is just one chain: the address of step k+1 is only known after the
data of step k arrives, and there is no other independent work to slip in.
Prefetch has no address to request, and AMAC has no other GETs to
run in turn. So S0+ for chase is exactly the same as S0. The only thing that can
cut it is a shorter latency per hop.

But the instructions rise **3× (42.1 → 125.4 per GET)**. The state of 8 slots does
not fit in the registers, so each GET also reads SRAM 14.8 times and writes it
11.5 times (S0: 2 and 0). The time now goes to the core working
(148 cycles per GET, CPI 1.18), not to waiting.

### Finding: hiding latency with software turns waiting into deciding
The pattern is the same in embed and hashget. Once prefetch or AMAC removes the
waiting, the bottleneck moves to the core's instructions:
- embed: 82 instructions to add up 16 numbers.
- hashget AMAC: 125 instructions per GET. Most of it is bookkeeping: which slot's
  turn it is, what state it is in, and which line to request
  next.

That is exactly the per-operation cost of choosing that we measured in stage 6, now
appearing on the memory side. An ordinary CPU can hide DRAM, but it has to
pay for it by deciding more, one instruction after another.

### The S1 target, now clear
- **hashget:** each GET needs on average 2.29 DRAM lines that depend on each
  other (±230 cycles of latency). With 8 traversals at once in
  hardware, the bound is ±29 cycles per GET. The DRAM bus is not the limit
  (2.29 × 4 = 9 cycles per GET). The core only has to hand over the key and collect
  the value, about 10 instructions. So S1's room over AMAC is roughly
  **5×** in time, and the energy falls too because 115 instructions per GET disappear.
  This is an estimate; S1 will measure it.
- **embed:** a walker that only fills a scratchpad is not enough, because the core
  still has to run 82 instructions per row. S1 for embed must
  pair the walker with vector lanes or an adder in its data
  path.
- **chase:** only the latency per hop can be cut.

## Step 4: chase rearranged by software (done)

### The question
One dependent chain cannot be sped up with prefetch or AMAC, because
N dependent hops need at least N × latency. The way out is to
change the structure: rearrange the placement of the nodes so that the traversal order
equals the address order. This is the idea of "memory that arranges itself" in
Blueshift's style. This step measures what it costs when an ordinary CPU
does it, as a reference for the hardware version later.

### The program (`bench/chaselin.c`)
The same random chain as chase (same seed and nodes), then two phases that are
measured separately:
1. **Rearrange:** traverse the old list once, copy each node to a new area
   in traversal order (node k in line k), and set its `next`
   to k+1.
   - This list is the only holder of its pointers, so there are no other pointers
     that need fixing. In general all those pointers need fixing,
     and that adds cost.
2. **Traverse the new list**, still through its `next` field.

The `-pf` version gives prefetch hints 8 nodes ahead, both for the destination of the
copy and for the traversal of the new list. This works because the placement is now
sequential. The testbench now prints a "phase" line for each additional marker.

### Results (per node)

| Phase | Version | Cycles | Instructions | Waiting | DRAM reads / writes | DRAM row hits |
| --- | --- | --- | --- | --- | --- | --- |
| Traverse the random list (chase, S0) | – | 111.5 | 10.0 | 89% | 1.00 / 0.02 | 7% |
| Rearrange | no hints | 180.3 | 10.0 | 93% | 2.00 / 1.01 | 56% |
| Rearrange | `-pf` | 122.5 | 17.0 | 84% | 2.03 / 1.01 | 56% |
| Traverse the new list | no hints | 75.3 | 11.0 | 83% | 1.00 / 0.01 | 99% |
| Traverse the new list | `-pf` | **21.0** | 18.0 | **4.8%** | 1.00 / 0.01 | 99% |

Source: `results/dram-s0.txt`, lines `phase` (rearrange) and `region`
(traverse the new list).

### What we read from it
- **Traversal after rearranging reaches the target: 4.8% waiting, 5.3×
  faster** than the random list (21.0 vs 111.5 cycles).
  - The remaining wait is exactly one cycle per line: the F1 cycle when the cache
    receives a line from DRAM. So the waiting for DRAM itself is gone.
  - Without prefetch hints, sequential placement only helps through DRAM row
    hits (latency 60 instead of 100), hence 75.3 cycles.
- **Prefetch hints almost double the instructions** in a loop this small
  (10 → 18). A sequential prefetcher in hardware would remove this
  cost. Modern CPUs have that prefetcher; our cache does not yet.
- **Rearranging is expensive: 122.5 cycles per node**, more than one
  traversal of the random list. Rearranging cannot escape the traversal of the old
  list, which is still one dependent chain. On top of that, each new node must
  first be read from DRAM before it is written (write-allocate cache), and written
  back later. The DRAM traffic is 2 reads + 1 write per node.
- **Break-even: about 1.35 traversals.** Rearranging in
  software loses if the list is traversed only once, and gains from the second
  traversal on:

| Number of traversals | Random list (million cycles) | Rearrange + traverse (million cycles) | Gain |
| --- | --- | --- | --- |
| 1 | 1.83 | 2.35 | 0.78× (loss) |
| 2 | 3.65 | 2.69 | 1.36× |
| 10 | 18.3 | 5.45 | 3.4× |
| many | – | – | approaches 5.3× |

### What rearranging on the memory side (S1) could change
The cost of 122.5 cycles per node above is the target for the hardware:
- Traversing the old list is still a dependent chain, but the latency per hop is
  shorter because the engine is close to the DRAM.
- There are no CPU instructions (now 17 per node), and the data passes through neither
  the cache nor the bus to the CPU.
- There is no need to read the destination node before writing it, because one full
  line is written at once. The traffic is 1 read + 1 write, not 2 + 1.
- It can be done in the background while the CPU does something else, so that
  the break-even point moves below 1.
How large that gain is, S1 will measure.

## Step 5: S1 for hashget, the walker on the DRAM side (done, time only)

### Design (`rtl/ref/walker.v`, synthesisable)
- It sits beside the DRAM controller. The controller's queue (`tb/mem_arb.v`)
  merges the requests of the cache and the walker, one per cycle.
- **The shape of the table is set once** through registers: address of the bucket
  array, address of node 0, node size, and the positions of the key, value and next
  words. This is "decide once".
- Per GET, the CPU only writes the key and the bucket number, then reads the value.
  The CPU does not run a single instruction of the traversal.
- The walker follows up to C chains at once (C contexts). Each line
  that arrives is decided on immediately: match, go on to `next`, or finished.
- The request and result queues hold 16 each. A result carries the GET's sequence tag,
  because GETs can finish out of order.
- Reading a result while the queue is empty stops the core clock until there is
  a result (a new signal `s_wait` in the cache), so there is no polling.
- The registers are at 0x20000; the RV32I core is still unchanged.

### Coherence: a cost that must be paid too
The first run gave a wrong checksum. The table is built through a write-back cache, so
some of the latest lines were still dirty in the cache and had not reached DRAM yet,
while the walker reads DRAM directly. The fix: the cache got a
**clean** command (a store to 0x30000) that writes all dirty lines to DRAM. The program
calls it before handing over the table. Its cost (about 2 cycles per cache
line, 512 cycles + write-backs) is counted in the measured region.

### hashget results (per GET)

| System | Cycles | Faster than S0 | Instructions | Waiting | DRAM reads |
| --- | --- | --- | --- | --- | --- |
| S0 | 260.8 | – | 42.1 | 79% | 2.19 |
| S0+ prefetch | 198.9 | 1.31× | 59.0 | 63% | 2.40 |
| S0+ AMAC | 159.7 | 1.63× | 125.4 | 7% | 2.29 |
| **S1, 8 contexts** | **55.4** | **4.71×** (2.88× over AMAC) | **31.0** | 30% | **4.26** |
| S1, 16 contexts | 43.2 | 6.04× (3.70× over AMAC) | 31.0 | 9.8% | 4.26 |
| S1, 8 contexts, 30 cycles closer | 43.3 | 6.02× | 31.0 | 10% | 4.26 |
| S1, 16 contexts, 30 cycles closer | 42.3 | 6.16× | 31.0 | 8.0% | 4.26 |

"Closer" (`T_NEAR`) is the assumption that the walker's access is 30 cycles
shorter, because it does not go through the cache path. Its default value is 0 (no
advantage), so that the main result does not depend on that assumption.

### What we read from it
- **S1 wins by far over the best ordinary CPU: 2.9–3.7× faster than AMAC,
  with 4× fewer instructions** (31 vs 125). The decision "where to
  next" moves from CPU instructions to hardware that is set up
  once.
- **With 8 contexts, the walker is the bottleneck.** Each GET needs 4.26
  sequential accesses × about 100 cycles ≈ 430 cycles, divided by 8 contexts ≈ 54
  cycles per GET, which matches the measured 55.4. With 16 contexts, or
  with a shorter latency, the bottleneck moves to the core: 31 instructions ≈ 39
  cycles per GET. At that point adding contexts no longer helps (16
  contexts + 30 cycles closer is only 42.3).
- **Waiting is not below 5% yet.** The remaining 8–10% is the core waiting for
  results. To go lower, the core must have other work (for example processing values
  that are already there), or the number of contexts must cover the whole latency.
- **The walker reads DRAM almost 2× more** (4.26 vs 2.19–2.40 lines
  per GET). It has no cache, so the buckets and nodes of popular keys
  (the keys are Zipf-skewed), which in S0 often hit in the cache, are now always read
  from DRAM. For energy this can be decisive, because one read of a DRAM line is much
  more expensive than one instruction. It must be measured before concluding that S1 is
  more economical. Possible improvements: a small cache in the walker for popular
  lines, or having the walker check the CPU cache first.
- **My earlier estimate was too optimistic** (±29 cycles per GET, 5× over
  AMAC). There are two causes: the number of DRAM reads per GET turned out to be 4.26
  and not 2.29, and the core's cost of 31 instructions per GET.

## Step 6: S1 on the board, with a 64-bit Rocket and DDR3 (done, time only)

The details are in `docs/walker-board.md`. The same walker was placed beside
the DDR3 controller of the Nexys Video board, together with a 64-bit Rocket core that
runs Linux. For hashget with the same table and keys:

| System | 2,048 GETs | Relative to S0+ |
| --- | --- | --- |
| S0+ (prefetch, huge page): the best on the board | 8.89 ms | 1 |
| S1, one command per GET | 4.20 ms | 2.1× |
| S1, batch command, one DRAM port per bank | **1.76 ms** | **5.0×** |

S1's time includes handing over the table from the cache to DRAM, 0.5 ms on average
(`rtl/board/walk_clean.v`).

- The direction is the same as in simulation: S1 wins by far over the best software.
  The numbers cannot be compared directly, because the core, clock and DRAM
  differ, and the batch mode did not exist yet in the step 5 simulation.
- **Even giving a command per GET is already too expensive.** With one command
  per GET, the walker mostly waits for the CPU. One command for the whole
  array removes that: "decide once" also applies to how the walker is
  told what to do.
- **The handover of the table can be cheap if we record who holds what.**
  Cleaning the cache the crude way takes 17.7 ms; with one bit per line of the
  table, 0.5 ms.
- The first batch-command bitstream answered one in 1.4 million GETs wrongly. It has
  been fixed and the numbers were measured again (`docs/walker-board.md`).

## Step 7: the walker at a higher clock (simulation, done, time only)

### The question
The board runs at 50 MHz. At a higher clock DRAM stays as slow in nanoseconds but
gets further away in cycles, while the core's own work gets faster. Does the walker's
lead survive that?

### How it was measured (`tools/sweep-ghz.sh`)
- The step 5 systems, unchanged, with **DRAM fixed in nanoseconds**: every DRAM time
  in cycles is its 1 GHz value times the clock in GHz (row miss 100 ns, row hit
  60 ns, bank busy 45 ns, one line per 4 ns on the bus). The core, its cache and the
  walker all run at that clock.
- hashget, 2,048 GETs, the same table and checksum as in step 5.
- **The software gets its best chance at each point:** plain, prefetch 2, 4, 8 and
  16 GETs ahead, AMAC with 8 slots, and AMAC with 16 where the cache has 16 MSHRs.
  The fastest of these is the reference.
- Two sizes of the same hardware: 8 MSHRs and 8 walker contexts (as in step 5),
  and 16 of each.
- 1 GHz with 8 is exactly step 5 again (113,468 and 327,095 cycles).

### Results (ns per GET; raw data in `results/sim-ghz.txt`)

| Clock | Best software, 8 MSHRs | Walker, 8 contexts | Lead | Best software, 16 MSHRs | Walker, 16 contexts | Lead |
| --- | --- | --- | --- | --- | --- | --- |
| 0.5 GHz | 264.6 (prefetch 2) | 78.4 | **3.38×** | 264.6 (prefetch 2) | 78.4 | **3.38×** |
| 1 GHz | 159.7 (AMAC 8) | 55.4 | **2.88×** | 159.7 (AMAC 8) | 43.2 | **3.70×** |
| 2 GHz | 79.7 (AMAC 8) | 54.7 | **1.46×** | 79.7 (AMAC 8) | 40.8 | **1.96×** |
| 3 GHz | 62.3 (AMAC 8) | 54.4 | **1.14×** | 62.3 (AMAC 8) | 40.1 | **1.55×** |
| 4 GHz | 59.6 (AMAC 8) | 54.4 | **1.10×** | 49.0 (AMAC 16) | 39.4 | **1.24×** |

All 75 runs give the host's checksum.

### What we read from it
- **The walker's lead shrinks as the clock rises:** from 2.9× at 1 GHz to 1.1× at
  4 GHz with 8 contexts, and to 1.24× with 16. It does not turn into a loss in this
  range, but it comes close.
- **The software speeds up with the clock, the walker does not.** AMAC goes from 160
  to 60 ns per GET, because most of its time is its 125 instructions per GET. The
  walker stays at about 54 ns: 4.26 DRAM reads per GET, one after another, about
  100 ns each, spread over 8 contexts. A faster clock does not shorten DRAM.
- **More contexts help less and less.** 16 contexts should halve the walker's time,
  but it only falls from 54 to 40 ns: with twice as many reads in flight, they wait
  longer for banks and the bus (an estimate from the numbers above: about 150 ns per
  read instead of 100).
- **The walker's extra DRAM reads become its main cost.** It reads 4.26 lines per GET,
  the software 2.2–2.4, because the walker has no cache for the popular buckets and
  nodes. At a low clock that does not matter, because the CPU is the bottleneck. At a
  high clock DRAM is the bottleneck, and reading twice as much costs directly. **A
  small cache in the walker (next steps, item 3) is therefore the first thing to
  try**, before more contexts.
- **This agrees with the board.** There the clock is 50 MHz and the lead is larger
  (7.2–8.1× for this table): the slower the CPU is next to DRAM, the more the walker
  wins. The board's numbers cannot be read as the lead at a high clock.

### Limits
- The core is still the small in-order RV32I with a one-cycle cache. A real 3–4 GHz
  core is out of order, with larger caches and its own prefetchers, so the software
  would be stronger still and the lead smaller than shown here.
- One DRAM channel with fixed nanosecond timings; no row buffer or refresh effects
  beyond the model's.
- It assumes the walker and the cache reach that clock. Their timing has not been
  checked beyond the FPGA.
- Time only, no energy.

## Step 8: a small cache for the walker (simulation, done, time only)

### The question
Step 7 found that at a high clock the walker is limited by its own DRAM reads: 4.26
lines per GET against the software's 2.2–2.4, because the core's cache keeps the popular
buckets and nodes and the walker has nothing. Does a small cache of its own close that
gap, and how much of the lead does it bring back?

### What was built (`rtl/ref/walker_cache.v`)
- A read-only, direct-mapped cache of 64-byte lines between the walker and the DRAM
  controller's queue. `rtl/ref/walker.v` is unchanged, so the board's walker is
  unchanged too.
- A request that hits is answered from the cache at the earliest 2 cycles later, in a
  cycle when no line comes from DRAM for the walker. A request that misses goes to DRAM
  one cycle late (the tag check), and its line is written into the cache on the way
  back.
- **Handover:** the whole cache is dropped when the core hands a table over (its cache
  clean, the store that already precedes every walk in `bench/hashget.c`). A line asked
  for before that is passed on but not kept. Writes by the core in between are not seen,
  as on the board: the table may change only between handovers.
- Off unless `WCACHE` is set in `tb/tb_rv32_dram.v`; with it off the system is wired as
  before.

### How it was checked
- `tools/test-walker-cache.sh`: hashget three times with every value changed in between
  (`-DROUNDS=3`), so a cache that kept old lines gives a wrong sum. It must match the host
  without a cache and with 32 and 256 lines. Two planted faults must be noticed: lines
  kept across a handover (wrong checksum) and a hit without a tag match (the walk goes
  astray and runs into the cycle limit). Both are.
- `tools/test-dram.sh`: every default run gives the cycles of `results/dram-s0.txt`.
- `tools/sweep-ghz.sh` as in step 7, with the walker also run with 32, 128 and 256
  lines (2, 8 and 16 KiB). All 105 runs give the host's checksum; the software runs are
  those of step 7.

### Results (ns per GET; raw data in `results/sim-ghz.txt`)

8 MSHRs and 8 walker contexts:

| Clock | Best software | Walker | + 32 lines | + 128 lines | + 256 lines | Lead with 256 lines |
| --- | --- | --- | --- | --- | --- | --- |
| 0.5 GHz | 264.6 | 78.4 | 78.4 | 78.4 | 78.4 | **3.38×** |
| 1 GHz | 159.7 | 55.4 | 44.9 | 39.7 | 39.5 | **4.04×** |
| 2 GHz | 79.7 | 54.7 | 44.2 | 35.4 | 30.6 | **2.60×** |
| 3 GHz | 62.3 | 54.4 | 44.0 | 35.2 | 30.6 | **2.03×** |
| 4 GHz | 59.6 | 54.4 | 43.8 | 35.2 | 30.4 | **1.96×** |

16 MSHRs and 16 walker contexts:

| Clock | Best software | Walker | + 32 lines | + 128 lines | + 256 lines | Lead with 256 lines |
| --- | --- | --- | --- | --- | --- | --- |
| 0.5 GHz | 264.6 | 78.4 | 78.4 | 78.4 | 78.4 | **3.38×** |
| 1 GHz | 159.7 | 43.2 | 39.9 | 39.5 | 39.5 | **4.05×** |
| 2 GHz | 79.7 | 40.8 | 32.6 | 26.3 | 23.2 | **3.43×** |
| 3 GHz | 62.3 | 40.1 | 31.1 | 25.5 | 21.8 | **2.85×** |
| 4 GHz | 49.0 | 39.4 | 31.4 | 25.2 | 21.6 | **2.26×** |

DRAM line reads per GET at 1 GHz with 8 contexts (the whole measured region, core
included; other points within 4%): 4.26 without a cache, 3.36 with 32 lines, 2.63 with
128 and 2.23 with 256, which is what the software reads (2.2–2.4).

### What we read from it
- **The cache brings back much of the lead.** At 4 GHz the walker's lead goes from
  1.10× to 1.96× with 8 contexts, and from 1.24× to 2.26× with 16. At 3 GHz it is 2.0×
  and 2.9×, against 1.14× and 1.55× without a cache. It still shrinks as the clock
  rises, only more slowly.
- **256 lines (16 KiB) cut the DRAM reads to the software's level,** 2.23 per GET, as
  expected: the core's own cache is also 16 KiB, direct-mapped, 64-byte lines. Even 32
  lines (2 KiB) take a fifth of the reads away, because the skewed keys make a few
  buckets and nodes very popular.
- **The core sets a floor of about 39 cycles per GET** (31 instructions to hand a GET
  over and take its value, plus waiting). At 0.5 GHz the walker is at that floor
  without a cache, so the cache changes nothing (the same 80,286 cycles); at 1 GHz it
  reaches it with 128 lines (8 contexts) or 32 (16 contexts). At the floor the core,
  not DRAM, limits the walker.
- **The walker is still DRAM-bound at 2–4 GHz** (its time hardly changes from 2 to
  4 GHz), but now with about as many reads as the software, while the software still
  spends most of its time on instructions.

### Limits
- **A 16 KiB cache is not free.** It is as large as the core's data cache, so the walker
  system now has twice the SRAM. Its area and energy have not been measured (step 2 of
  the next steps); the energy saved in DRAM reads has to pay for it.
- The table is read-only between handovers, as everywhere in this note.
- Direct-mapped, no replacement policy beyond that; no bank conflicts in the cache.
- All limits of step 7 still apply: a simple in-order core, one DRAM channel, the clock
  not checked beyond the FPGA, time only.

## Step 9: S2, a memory that owns its table (simulation, done, time only)

### The question
The walker of S1 only reads. The core builds and changes the table, and after every
change it must hand the table over (write its cache back). On the board the walker
loses when the table changes more often than about every 64–128 lookups. What if the
core never touches the table, and the walker does the PUTs and DELETEs too?

### What was built (`rtl/ref/kv_walker.v`)
- **The core gives a key, a value and an operation** (GET, PUT, DELETE) and takes a
  result. The walker hashes the key, walks the chain, and reads and writes DRAM. The
  table's layout is that of S1.
- **No handover:** nothing of the table is ever in the core's cache.
- **No address of the table reaches the core.** User code on Linux would need neither a
  huge page nor a physical address: only the walker's register page and, for batches,
  one fixed buffer for the lists, mapped once by a driver, as a network card's rings
  are. This is a property of the design; the simulation has no virtual memory and no
  Linux, so it is not proven.
- **Order:** operations on one bucket are done in the order they were given; GETs on one
  bucket may overlap. An operation that must wait holds back those behind it.
- **Two ways to give operations:** one by one through registers, or one command for a
  whole list in DRAM (a batch), whose results the walker writes to another list.
- **Nodes** come from a stack of 256 freed ones on chip, else from the next unused one.
- `rtl/ref/walker_cache.v` also takes the walker's writes now (write-through, by word).
- `rtl/ref/walker.v` is unchanged.

S2 is on the board since 2026-12-22, without the cache of its own: `docs/walker-board.md`,
"The walker that owns its table (S2)". This step is about the simulation.

### How fast can it run? (`tools/kv-timing.sh`, an estimate)
Steps 7 and 8 assumed that the walker reaches the core's clock. For S2 this was checked
by mapping the RTL onto ASAP7 cells (yosys and abc) and taking the slowest path between
flip-flops:

| Part | Slowest path | Highest clock |
| --- | --- | --- |
| Hash in one cycle (first version) | 752 ps | 1.3 GHz |
| Hash in three steps (now; the slowest step) | 329 ps | 3.0 GHz |
| Same-bucket check, 8 / 16 contexts | 221 / 226 ps | 4.5 / 4.4 GHz |
| **Whole walker**, 8 DRAM requests queued | 1,288 ps | **0.8 GHz** |
| **Whole walker**, 16 DRAM requests queued | 1,334 ps | **0.7 GHz** |

- **The slowest path starts where a line arrives from DRAM:** in one cycle the walker
  picks words out of the line, compares the key, computes the next address and queues
  the next request.
- **This is optimistic.** Nothing is placed, so wires cost nothing; the walker's cache is
  not included; the simulated walker queues 64 requests, not 16; and ASAP7 is a research
  library, not a process one can order. **We therefore take 0.5 GHz as what this RTL
  might reach.** More pipeline steps would raise it; the next section asks whether that
  is needed.

### A clock of its own
In a chip the walker need not share the core's clock. `WDIV` in `tb/tb_rv32_dram.v`
gives the walker and its cache a whole fraction of it. Everything that crosses goes
through queues with two flip-flops of synchronisation (`tb/wk_bridge.v`), so the
crossing's cost is counted.

The rule to test: **the walker's clock has to keep up with the DRAM channel, not with the
core.** The modelled channel delivers a line every 4 ns, so a walker that takes one line
a cycle needs at least 0.25 GHz.

### When the DRAM controller says wait
A real controller has a queue of finite size and refuses a request when it is full. The
first version of S2 never asked. Now:
- **A request stays on the walker's outputs, unchanged, until the controller takes it.**
  Its cache and the queue between the clocks do the same. Lines coming back are always
  taken, so nothing can lock up.
- **The walker's own queue cannot overflow while it waits:** each operation can have at
  most two writes and one read in it.
- **A batch result counts as written only once the controller has it.** Before, the
  walker assumed that two cycles after sending were enough. With a controller that
  refuses, the core could then have read an old result.

`MQ` in `tb/tb_rv32_dram.v` limits the modelled controller to so many unfinished
requests.

### How it was measured (`bench/kvmix.c`, `tools/sweep-kv.sh`)
- 2,048 operations on hashget's table (16,384 keys, 8,192 buckets, the same skewed keys),
  in three mixes: GETs only; 10% writes (8% PUT, 2% DELETE); 50% writes (40% and 10%).
- Opponents on the same core: plain, prefetch 4 ahead, AMAC with 8 slots and, with 16
  MSHRs, 16. The best of these is the reference at each point. S1 is run too: GETs at
  the walker, writes by the core, a handover before the next GET.
- DRAM fixed in nanoseconds as in step 7. S1's walker runs at the core's clock.

### Results (ns per operation; raw data in `results/sim-kv.txt`)
Core at 4 GHz, 16 MSHRs, 16 contexts, **S2 at 0.5 GHz**, operations through registers:

| Mix | Best software | S1 (at 4 GHz) | S2 | S2 + 256 lines |
| --- | --- | --- | --- | --- |
| GETs only | 63.8 | 38.1 | 39.3 (1.62×) | 26.7 (**2.39×**) |
| 10% writes | 79.5 | 88.2 | 40.1 (1.98×) | 26.8 (**2.97×**) |
| 50% writes | 121.2 | 226.2 | 54.3 (2.23×) | 28.2 (**4.30×**) |

The same with 8 MSHRs and 8 contexts:

| Mix | Best software | S1 (at 4 GHz) | S2 | S2 + 256 lines |
| --- | --- | --- | --- | --- |
| GETs only | 63.8 | 54.0 | 56.4 (1.13×) | 32.3 (**1.97×**) |
| 10% writes | 79.5 | 97.5 | 52.1 (1.53×) | 31.6 (**2.51×**) |
| 50% writes | 121.2 | 226.3 | 61.6 (1.97×) | 32.7 (**3.71×**) |

The walker's clock (core at 4 GHz, 16 contexts, GETs only):

| Walker's clock | Registers | Registers, 256 lines | Batch | Batch, 256 lines |
| --- | --- | --- | --- | --- |
| 4 GHz, no crossing | 37.5 | 19.5 | 39.5 | 23.6 |
| 2 GHz | 37.6 | 20.6 | 40.5 | 23.4 |
| 1 GHz | 37.9 | 21.5 | 40.7 | 23.8 |
| 0.5 GHz | 39.3 | 26.7 | 40.0 | 24.1 |
| 0.25 GHz | 45.8 | 44.1 | 42.0 | 26.4 |

Core at 1 GHz, 16 MSHRs, 16 contexts (best software 209.8, 186.5, 180.3; S1 42.1, 139.9,
356.9):

| Mix | Registers, walker at 1 GHz | at 0.5 GHz | Batch, 256 lines, 1 GHz | at 0.5 GHz |
| --- | --- | --- | --- | --- |
| GETs only | 45.8 | 63.9 | 25.7 | 26.2 |
| 10% writes | 46.5 | 64.3 | 25.9 | 26.2 |
| 50% writes | 54.5 | 67.5 | 28.4 | 28.7 |

How large the controller's queue must be (`MQ`; core and walker at 1 GHz, 16 contexts, GETs
only; raw data in `results/sim-kv-wait.txt`):

| Requests the controller holds | Registers | Registers, 256 lines | Batch | Batch, 256 lines |
| --- | --- | --- | --- | --- |
| no limit | 45.8 | 45.0 | 40.0 | 25.7 |
| 32 | 45.7 | 45.0 | 39.8 | 25.8 |
| 16 | 45.8 | 45.0 | 41.3 | 25.9 |
| 8 | 53.9 | 45.1 | 58.7 | 34.3 |
| 4 | 96.7 | 52.7 | 105.5 | 60.3 |

And the first table's system again (core at 4 GHz, S2 at 0.5 GHz, through registers, 256
lines), against the same best software:

| Mix | No limit | 16 requests | 8 requests |
| --- | --- | --- | --- |
| GETs only | 26.7 (2.39×) | 26.8 (2.38×) | 30.0 (2.13×) |
| 10% writes | 26.8 (2.97×) | 26.8 (2.96×) | 29.6 (2.68×) |
| 50% writes | 28.2 (4.30×) | 28.2 (4.29×) | 31.2 (3.88×) |

### What we read from it
- **A controller that holds as many requests as the walker has contexts costs almost
  nothing:** at most 5% in a batch, nothing through registers. With half as many it costs
  up to about a half more time, and S2 with a cache still leads.
- **Writes no longer hurt.** S1 loses as soon as the table changes: 0.90× with 10% writes
  and 0.54× with 50% at 4 GHz. S2 wins in every mix, and by more the more is written,
  because the software gets slower and S2 hardly does.
- **The walker does not need the core's clock.** Without a cache, going from 4 to 0.5 GHz
  costs 5–9%; the drop comes at 0.25 GHz, where the rule puts the limit. More pipeline
  steps would gain little here.
- **With a cache the clock matters more,** because a hit does not wait for DRAM: through
  registers 21.5 ns at 1 GHz and 26.7 at 0.5.
- **A batch makes a slow walker good enough.** Through registers every result is a round
  trip between the clocks. With one command for the list the time hardly depends on
  the walker's clock: 26.4 ns at 0.25 GHz, against 44.1. "Decide once" again.
- **What limits S2 without a cache is how many operations run at once.** With about 100 ns
  per read and a line every 4 ns, some 25 reads must be in flight to fill the channel;
  S2 has 8 or 16 contexts.

### How it was checked
- Every simulation of the sweep gives the host's checksum (66 of software and S1, 132 of
  S2), which covers each result and the number of nodes compared.
- `tools/test-kv.sh`: the heaviest mix through registers and in a batch, without and with
  a cache, and with the walker at half the clock. Six planted faults must be noticed, and
  are: order on a bucket lost, a one-word write that writes the line, a wrong node
  reused, a write that misses the cache, and two ways of keeping a line that was written
  while it was on its way. The last two never changed a benchmark's checksum, so
  `tb/tb_walker_cache.v` forces that order of events on the cache alone.
- `tools/test-kv-wait.sh`: the walker alone against a memory that refuses at random, up to
  400 cycles on end, returns lines in any order and gives a read the contents of the moment
  it was taken. Nine configurations give the results of a plain key-value model. Ten
  runs with nine planted faults are all noticed, among them the old way of counting batch
  results, and the two ways of keeping a written line that no benchmark shows.
- With no limit the waiting changes nothing: of 8 runs at 1 GHz compared with the version
  before, 6 are equal in every count, and the two batches without a cache differ by less
  than 0.5%, since their results are counted a cycle earlier. The tables of batches
  above, except the one with `MQ`, are from before.
- `tools/test-walker-cache.sh` passes with the extended cache, and `tools/test-dram.sh`
  gives the cycles of `results/dram-s0.txt` for every default run.

### Limits
- **Time only.** Energy and area are not measured, and the 256-line cache
  doubles the SRAM of the system.
- The GETs-only opponent is weaker than in step 7: AMAC here also handles writes. Step
  7's best software takes 49.0 ns per GET at 4 GHz with 16 MSHRs; against that S2 at
  0.5 GHz with a cache would lead by 1.8×, not 2.4×.
- **Writing the batch's list is not counted:** it is input, made before the measured region.
  In the software's favour, its bucket numbers are input too, while S2 hashes each key.
- **Only the walker is refused.** The core's cache is always served, so the software's times
  do not include a limited controller. The model limits the number of requests in all;
  LiteDRAM on the board has a queue for each bank.
- The clock estimate is for walker queues of 8 and 16 requests. To wait safely the queue
  needs at least 36 entries with 8 contexts and 60 with 16, which makes the slowest path
  longer.
- 32-bit keys and values, a table of fixed size, at most 256 freed nodes kept.
- The core is the simple in-order one of the earlier steps.

## Next steps
1. **An out-of-order reference.** A core that can overlap misses by itself is
   the walker's toughest opponent.
2. **Energy** for all systems: logic in the ASAP7 netlist (including the walker),
   SRAM from CACTI, DRAM per event, and area in µm²
   (`tools/measure-dram-energy.sh` already exists, not yet run to completion).
   This decides whether the 4.26 DRAM reads per GET are covered by the instructions
   that disappear, and whether the walker's own cache (step 8) pays for itself.
3. A small cache for the walker (popular lines): done in simulation (step 8). Not yet
   on the board.
4. S1 for chase: a rearranger on the memory side. For embed: walker +
   adder (done on the board, `docs/walker-board.md`; not yet in this simulation).
5. S2 (step 9) on the board: done, for batches (`docs/walker-board.md`). Still open: freed
   nodes kept in a list in DRAM, a driver so that programs need no physical address, and
   its cache.
6. Sensitivity tests: latency 50, 100, 150 ns, data size, and key skew. (The clock,
   which is latency in cycles, and the MSHRs and AMAC slots: step 7.)
7. S2 in a real program: in Valkey it could take over only 7–19% of the time, too little
   to build it (`docs/valkey-plan.md`). In DuckDB it is 44–64% of pure joins but 12–16% of
   the TPC-H queries (`docs/hashjoin-share.md`). Bringing the record found into the CPU's
   cache too would help Valkey (limits 1.5–1.7×) but hardly TPC-H.
