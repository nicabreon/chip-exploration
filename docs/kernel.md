# Stage 5: a mini space-arranging kernel

## The question

The concept document describes the kernel of the sea of cells as something that
arranges space: it divides regions of cells among programs, not slices of time. Its
mechanisms are in the cells, and its policy runs as an ordinary program. Two open
questions of the concept concern this stage:

- How much area and energy does the permission checker take in every cell?
- How fast can the kernel compact regions that have become fragmented?

This stage answers both for a mini version, and runs the kernel on the board. Before
that, at the owner's request, the cell was made more economical (v0.1) so that the
board fits more cells.

## Cell v0.1: more economical, same behaviour

Three changes, without changing the behaviour of cell v0:

| Change | Contents |
| --- | --- |
| Token register | a token from the router enters a register first, so the critical path router → engine is cut; one more cycle per token |
| Tables in LUTRAM | the task tables (2 × 16 × 32 bits) and the 16 accumulators become small RAMs with one write port and asynchronous read. What must be seen for all tasks at once (whether the task is a SEND, how many signals it waits for) and the accumulator-filled flags stay in flip-flops |
| MAC in a DSP | `cell_mac` (accumulator + a × b, INT8) becomes a module of its own; Vivado maps it to one DSP48 |

Tests: `tools/test-cell.sh` (2×2 to 8×8) and `tools/test-board.sh` pass. The results,
link traversals and MACs are still exactly the same as the simulator's. The cycles go
up by 1–7 per layer because of the token register.

### Artix-7, one cell (measured, Vivado 2026.2, place and route, period 10 ns)

| | Cell v0 | Cell v0.1 | Cell v0.2 |
| --- | --- | --- | --- |
| LUT | 2,383 | 1,710 (−28%) | 1,984 |
| Flip-flop | 1,976 | 1,098 (−44%) | 1,183 |
| Engine: LUT / FF | 1,276 / 1,476 | 725 / 598 | 836 / 632 |
| Router: LUT / FF | 1,034 / 500 | 951 / 500 | 1,081 / 540 |
| DSP / BRAM36 | 0 / 4 | 1 / 4 | 1 / 4 |
| Fmax | 66.6 MHz | 94.6 MHz | 94.1 MHz |
| 4×4 mesh, synthesis only | 32,054 LUT | 22,067 LUT | 25,005 LUT |

Now the router is the largest part. Its input queues (5 × 2 flits) and its crossbar
are the next target if the board needs more cells. In v0.2, the router grew by 14%
because the flit is 4 bits wider and because of the tag comparators for multicast; the
engine grew by 15% because of the tag, the budget and their checks.

### ASAP7, energy (measured, `tools/measure-cell.sh`, block clock gate)

| | Cell v0 | Cell v0.1 | Cell v0.2 |
| --- | --- | --- | --- |
| MAC with its controller | 878 fJ | 915 fJ | 992 fJ |
| Idle engine, clock gate per register | 332 fJ/cycle | 304 fJ/cycle | 313 fJ/cycle |
| Idle engine, asleep | 2.7 fJ/cycle | 2.7 fJ/cycle | 2.8 fJ/cycle |
| Engine area | 1,173 µm² | 1,183 µm² | 1,208 µm² |
| Hop, full load | 135 fJ | 135 fJ | 140 fJ |
| Router area | 294 µm² | 294 µm² | 316 µm² |

The changes that help the FPGA are almost neutral on a chip, but not free:

- The first version of v0.1 gave a MAC of 972 fJ (+11%). The ADDV adder now reads the
  accumulator through the shared read port, so it changed value along with it in every
  MAC cycle even when not used. Its input is now held at 0 when it is not used:
  915 fJ (+4%).
- The rest comes from the token register and the shared read port.

## Cell v0.2: the kernel mechanisms

| Mechanism | In the cell | Who writes it |
| --- | --- | --- |
| Region tag | a 4-bit register `own` (0 = free cell). The engine accepts only tokens that carry the tag of its cell; other tokens are taken, then dropped and counted (`ev_deny`). Tokens sent by a cell carry its tag | kernel, address 0x020 |
| Budget | a MAC allowance (24 bits). When it runs out, the engine stops: its task is abandoned, there is no SEND, and every token that arrives is dropped, so that the network keeps flowing | kernel, address 0x021 |
| Scrub | 1,024 cycles: the SRAM is zeroed one row per cycle, and the engine is held in reset (tasks, accumulators, tag, budget). The router keeps running, so the traffic of other regions passes through | kernel, address 0x022 |

The flit grows by 4 bits (51 bits): the region tag of the sender. Column multicast now
copies only to cells with the same tag, so a region below can be fed through the region
above it without disturbing it. The configuration bus belongs to the kernel alone;
programs have no instruction that writes to it.

This is a mini version of the capability in the concept: the region is checked, but not
yet the address and the rights per pointer.

### What it costs (measured)

- **ASAP7:** an A/B test on v0.2 with the tag and budget checks disconnected:
  MAC 981 fJ and engine area 1,188 µm². So the mechanism itself is ≈ 1% of the energy
  per MAC and 1.7% of the engine area.
  - The rest of the increase from v0.1 (915 → 981 fJ) does not come from the checking
    logic: the MAC path did not change. Our guess: variation in the `abc` mapping and
    the 4 tag bits in the token register. Not yet investigated.
- **Router:** area +7.5% and hop +3.5%, because the flit is 4 bits wider.
- **Artix-7:** LUTs +16% compared with v0.1 (1,710 → 1,984), Fmax stays at ≈94 MHz. In
  the FPGA the cost is felt more than in ASAP7: the wider flit enlarges every router
  multiplexer, and FPGA LUTs are not as economical as standard gates for that.

## The mini kernel

The policy runs on the host, in Rust (`sim/src/kernel.rs`):

| Part | Contents |
| --- | --- |
| `Space` | who owns each cell; first fit for rectangles |
| `Image::place` | the loader: a program is made for a region of its own at (0, 0), then shifted to any region and given a tag. The SEND destinations are shifted too and checked to stay inside the region |
| `Kernel` | `load` (find a region, tag, configuration, budget), `free` (scrub every cell), `run` (the injections of the regions are interleaved, so that all of them work at the same time) |
| `Script` | commands for the board: write configuration, run a phase, wait for a scrub |

On the board, `rtl/board/board_kernel.v` runs that script. It is the hand of the
kernel, not its brain. The kernel in the concept is spread over the spare cells of
every tile; here it is still outside the mesh. That is deliberate: what is tested is the
mechanisms.

## The scenario on the board

The 8×8 mesh is divided into four 4×4 quadrants. Each program is an AI layer (weight
block 4×16 per cell, batch 4).

| Phase | Kernel steps | What must happen |
| --- | --- | --- |
| 0 | load A (0,0), B (4,0), C (0,4), D (4,4) | A and B: 64 correct results each |
| | C: its column 0 sends results to an ADDV task that belongs to A, like a program that slipped past the loader's check | 64 tokens denied by the cells of A; the results of A stay correct |
| | D: a budget of 100 MACs per cell, although it needs 256 | 16 cells stop, no results from D |
| 1 | release B and D (scrub); load E where B was: the tasks of B with no weights written; load F where D was | E: 64 results, all of them 0 (the SRAM has been zeroed; without the scrub, the weights of B would leak into the results of E). F: 64 correct results |
| 2 | release C; load A again at (0,4) | results exactly the same as A at (0,0): the same program in another place |

A run passes when every result is what is expected for its phase and its cell, there are
no other results, and the MACs (26,176), denied tokens (64) and stopped cells (16) are the
same as the kernel's count.

### Simulation (measured, `tools/test-kernel.sh`, iverilog)

It passes, four runs in a row. The status line:

    LK  p=00000008 runs=00000003 fail=00000000 errs=00000000 cycl=00003786
        outs=00000140 xout=00000140 deny=00000040 xden=00000040
        macs=00006640 xmac=00006640 stop=00000010 xstp=00000010 scrb=000003ff

One full run is 14,214 cycles. Most of them go to 4,182 configuration commands (two
cycles per command) and three scrubs (1,023 cycles each).

### Mutation test (measured)

To make sure that the checks really catch faults, three mechanisms were broken one by
one in a copy of the RTL:

| Mutation | Result |
| --- | --- |
| no tag check (`tag_ok = 1`) | FAIL |
| scrub does not zero the SRAM | FAIL |
| budget ignored (`stopped = 0`) | FAIL |
| no mutation | PASS |

### On the board (measured)

`KERNEL=1 P=8 tools/fpga-board.sh build` (cell v0.2, 50 MHz): timing met (WNS +0.170 ns,
WHS +0.021 ns, build 35 minutes).

| Resource | Used | Of |
| --- | --- | --- |
| LUT | 108,388 (81%) | 133,800 |
| Flip-flop | 71,308 (27%) | 267,600 |
| Slice | 31,210 (93%) | 33,450 |
| BRAM36 | 268 (73%) | 365 |
| DSP | 64 (9%) | 740 |

On the board: 12,975 runs in a row in ≈3.5 seconds, 0 failed, 0 errors. Every status line
is the same as in simulation: results, denied tokens, MACs, stopped cells, and
14,214 cycles per run.

    LK  p=00000008 runs=000032af fail=00000000 errs=00000000 cycl=00003786
        outs=00000140 xout=00000140 deny=00000040 xden=00000040
        macs=00006640 xmac=00006640 stop=00000010 xstp=00000010 scrb=000003ff

A 9×9 mesh with cell v0.1 (the AI layer of stage 4) fits but misses timing at 50 MHz
(WNS −0.277 ns; slices 99.9%, BRAM 91%). An 82nd cell does not fit: every cell uses
4 BRAM36.

## Fragmentation and compaction (model, `lautan-sim kernel-frag`)

The question of the concept: how fast does the kernel compact regions? This model does
not measure hardware. It uses the same kernel policy (`Space`, first fit) on a 64×64 sea
with a random stream of programs.

The assumptions:

- one program arrives per step; width and height random from 2, 4, 8, 16;
- geometric lifetimes;
- one moved cell carries 4,128 flits (the full 16 KiB SRAM + 32 task words);
- all cells move at the same time with XY routing;
- time = flits on the busiest link (one flit per cycle per link): a lower bound;
- energy = hops (the model of stage 1) + SRAM reads and writes (CACTI, a write is taken
  as equal to a read).

The policy when a new program does not fit although there are enough free cells:

| Policy | Contents |
| --- | --- |
| none | reject the program |
| full | rearrange all regions, largest first |
| local | choose the place that collides least with other regions; move only the regions that are hit to free places |

| Offered load | Compaction | Programs accepted | Average cells in use | Compactions per 1000 programs | Cells moved per compaction | Cycles per compaction (lower bound) | Longest | Energy per compaction |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 50% | none | 99.2% | 49.4% | 0 | - | - | - | - |
| 50% | full | 99.9% | 50.9% | 6.5 | 2,402 | 127,684 | 165,120 | 117.3 µJ |
| 50% | local | 100.0% | 50.9% | 9.7 | 108 | 50,345 | 123,840 | 4.9 µJ |
| 70% | none | 96.0% | 59.9% | 0 | - | - | - | - |
| 70% | full | 98.5% | 67.6% | 28.3 | 2,403 | 126,641 | 198,144 | 104.5 µJ |
| 70% | local | 99.2% | 69.3% | 64.8 | 93 | 47,053 | 132,096 | 4.3 µJ |
| 90% | none | 92.3% | 65.9% | 0 | - | - | - | - |
| 90% | full | 94.8% | 76.5% | 42.1 | 2,452 | 126,487 | 189,888 | 98.5 µJ |
| 90% | local | 96.6% | 81.5% | 138.7 | 77 | 43,412 | 132,096 | 3.6 µJ |
| 110% | none | 89.0% | 69.5% | 0 | - | - | - | - |
| 110% | full | 91.0% | 80.0% | 42.6 | 2,569 | 125,814 | 198,144 | 98.4 µJ |
| 110% | local | 93.3% | 87.4% | 192.2 | 68 | 40,499 | 132,096 | 3.2 µJ |

How to read it:

1. **Fragmentation is real, but not severe.** Without compaction, at 110% load only
   69.5% of the cells are in use, and 11% of the programs are rejected.
2. **Local compaction is much better than a total rearrangement.**
   - Cell use rises to 87.4%.
   - 22–38× fewer cells are moved per compaction (68–108 compared with 2,402–2,569).
   - Its energy is ≈3–5 µJ, compared with ≈100 µJ.
3. **The answer for the concept:** one local compaction is ≈40–50 thousand cycles, or
   ≈45 µs at 1 GHz. Its time is limited by the busiest link, because one cell carries
   16 KiB. It happens once every 5–100 programs that arrive.
   - Express lanes, or moving only the SRAM that is in use, will shorten it.
   - The scrub (1,024 cycles, all cells at the same time) is not the expensive part.

## What it means

1. **The permission checker is cheap.** The region tag and the budget take ≈1% of the
   energy per MAC and 1.7% of the engine area (ASAP7). The concept's question "how much
   area does the permission checker take" is answered for the region version. A capability
   per pointer will be more expensive and has not yet been measured.
2. **The mechanisms are enough for basic isolation.** On the board, a program that writes
   to another region is denied, a program that runs out of budget stops without stopping
   the network, and the weights of an old program do not leak into a new one. All of that
   happens in the cells, without a CPU watching over them.
3. **Dividing space can be dense.** With local compaction, 81–87% of the cells are in use
   at high load. In the model it costs ≈45 µs and 3–5 µJ per compaction.
4. **The largest cost of the cell is now not permissions but the controller.** A MAC with
   its controller is ≈4× a bare MAC. That is the target of the next stage: one controller
   for many MACs, compared with references measured in the same way (a systolic array, and
   in-order and out-of-order RV32 cores).

## Limits

- The kernel (the policy) is still on the host, not in spare cells of the mesh.
- 4-bit tag: 15 regions at once, and a tag is not reused within one script. A real kernel
  needs a wider tag, or a clean-up of stale tokens before a tag is reused.
- There are no messages between regions yet: lent capabilities, as in the concept, have
  not been made yet. Tokens of another region are always denied.
- Moving a region on the board means a scrub and then a reload from the host. There is no
  cell-to-cell COPY command yet. The COPY cost above is a model.
- The budget is counted in MACs only, not yet in cycles or measured energy.

## How to repeat it

| Command | Result |
| --- | --- |
| `cd sim && cargo test --release` | tests of the loader, first fit, script, fragmentation |
| `sim/target/release/lautan-sim kernel-frag` | the fragmentation table above (≈45 seconds) |
| `tools/test-kernel.sh` | the 8×8 kernel scenario in iverilog |
| `KERNEL=1 P=8 tools/fpga-board.sh build`, then `program`, then `read` | the kernel scenario on the board |
