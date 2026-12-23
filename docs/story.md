# The story of this repository: from a sea of cells to the walker

This repository is a record of the search for a chip concept. **The final concept has
not been found yet.** It holds ideas that were dropped and ideas still being pursued,
and both are kept on purpose. This page is the long version of the introduction in the
[README](../README.md): why each part exists, and how one led to the next.

The rule has been the same from the start: build the idea, measure it, compare it with
a strong opponent, then keep it or drop it. A weak opponent makes any idea look good.

## In short

| Chapter | Question | Answer | What followed |
| --- | --- | --- | --- |
| 1 | Is moving data to a neighbour expensive? | No, about the price of one add | The sea of cells was worth trying |
| 2 | Can a sea of cells really be built? | Yes, it runs on an FPGA without errors | It only had to be compared with the rest |
| 3 | Is it more efficient than what exists? | **No** | The cells were dropped |
| 4 | Then where does the energy go? | Into deciding, for every operation; and into DRAM | The principle "decide once, for many operations" |
| 5 | Does that principle hold for memory? | Yes, 2.9× faster in simulation | The walker |
| 6 | Does it survive on real hardware? | Yes, 7.2–8.1× for a 544 KiB hash table | The walker is a candidate, not yet the answer |

## Chapter 1. Starting from a common belief

The chip world has a widely held rule: computing is cheap, moving data is expensive.
If that is true, the best chip is one whose data goes nowhere. That gave the **sea of
cells** (*lautan sel* in Indonesian): many small cells without a central CPU. Each cell
has its own memory and its own compute, and talks only to its neighbours.

Before anything was built, the condition for it was measured. If one hop to a neighbour
cost far more than the computation, the idea would die on the spot.

- **A hop turned out to be cheap:** 293 fJ with a 100 µm wire, or 1.15× one 32-bit add
  ([stage 1](hop-energy.md)).
- **For AI, hops are rare:** about 1% of the energy if each cell holds 16 KiB of
  weights. For large FFTs it is the opposite, and communication dominates
  ([stage 2](cell-simulation.md)).
- **Reading a cell's own memory is affordable too,** as long as it is read in wide rows
  ([SRAM energy](sram-energy.md)).

All three passed, so the cell was built.

## Chapter 2. The cell was built, and it ran

One cell was written in Verilog and matched against the simulator down to the number of
hops ([stage 3](cell-rtl.md)). Then 49 cells were put on a Nexys Video FPGA board and
ran an AI layer 2.7 million times without a single error ([stage 4](cell-board.md)).
After that came a mini kernel that divides regions of cells among several programs, so
that one program cannot disturb another. It costs about 1% energy per MAC
([stage 5](kernel.md)).

Technically this was a success. But one number did not sit right: one multiplication
inside the cell took 878 fJ, while the multiplication itself takes only 221 fJ. Almost
all of the rest went to its **controller**, not to moving data.

## Chapter 3. Put to the test, and beaten

"It runs" does not mean "it is better". So two opponents were built and measured in
exactly the same way ([stage 6](comparison.md)):

- **For AI, the opponent was a systolic array.** The improved cell (one controller for
  16 multiplications) went from 875 down to 323 fJ. It wins at small batches and ties at
  medium ones, but loses at large ones: 259 fJ for the systolic array, which is also
  2.9× denser.
- **For ordinary programs, the opponent was a simple RV32I CPU core.** The cells used
  **2.8–3.7× its energy** and about 15× its area. The cell side here is a model whose
  costs were measured on RTL, not a complete mesh.

Development of the cells stopped here. The code, the tests and the numbers are kept, so
that others need not walk the same road again, and so that the conclusion can be checked
or refuted.

## Chapter 4. Why it lost, and what was found

The defeat was taken apart gate by gate. The result became the main finding of this
repository, [*What costs energy is deciding, not moving data*](report.md):

- **What costs is deciding.** In that CPU core, about 76% of an instruction's energy
  goes into fetching the instruction, reading it and choosing its data. Choosing two
  operands out of 31 registers alone takes 36%, three times the ALU.
- **The cell pays the same price in another form.** Even without a central CPU, each
  cell must still choose its task and its operands: 42% of the energy each time it
  works.
- **A systolic array is efficient because it chooses nothing.** Its paths are fixed in
  its wiring.

So the belief of chapter 1 needs sharpening: short distances are cheap. What costs is
deciding for every operation, plus the long trip to DRAM. Others have said this before;
what is added here is the measurement. From it came the principle used ever since:
**decide once, for many operations.**

## Chapter 5. The same principle, taken to memory

That left the second large cost, DRAM. The idea that memory could understand the
structure of its own data was popularised by Blueshift Memory. Their design is not
published, so what was built here is our own version
([memory that knows its data](structured-memory.md)).

First an ordinary CPU was measured. When it follows a random chain, 89% of its time goes
into waiting for DRAM. The best software technique (AMAC) can hide that waiting, but
takes 125 instructions per lookup, up from 42. **Waiting turned into deciding**, exactly
the cost found in chapter 4.

So the **walker** was built. The walker is a *memory-side traversal engine*: a small
unit beside the DRAM controller that is told the shape of a data structure once and then
follows it by itself for thousands of requests. It runs no instructions, and it is not a
page table walker, the part of a CPU that translates addresses. In
simulation it is 2.9× faster than AMAC, with 31 instructions per lookup. Its weakness is
on record too: it reads DRAM almost twice as often, because it has no cache.

## Chapter 6. Tested on real hardware

The simulation used our own CPU and our own DRAM model, so its result was not convincing
enough. The walker was then put on an FPGA, beside a 64-bit core made by others
(Rocket), real DDR3 and Linux ([the walker on the board](walker-board.md)). The road was
not smooth, and each obstacle taught something:

1. **Giving orders one at a time is too expensive:** only 2.1×. One command for the
   whole list raised that to 5.0×. "Decide once" turned out to hold for the way the
   walker is told what to do as well.
2. **Handing the table over from the CPU's cache took 17.7 ms.** By keeping track of
   which lines the CPU holds, it is now about 0.5 ms.
3. **There were 64 wrong answers in 88.8 million.** The cause was one Vivado warning
   that had been overlooked. Since the fix, none in 154.9 million were wrong.
4. **Perhaps a smarter CPU does not need a walker?** Tried with an out-of-order core
   (NaxRiscv): the gain stays, 5.4–5.7×.
5. **On large tables the walker at first lost badly,** down to 0.17×, because its
   bookkeeping covered only 2 MiB. Extended to 16 MiB, it wins at every size tested, with
   2,048 lookups per table change.
6. **The CPU was too slow at reading the answers.** Improving the program alone raised
   the result to **7.2–8.1×** for a 544 KiB table.

The walker still loses when its table changes more often than about once every 64–128
lookups.

## Where we are now

The walker is the strongest candidate so far, but **not yet the answer**. Still open:

- **Its energy has not been measured.** This matters most. The original goal was
  performance per watt, and only the speed has been shown.
- **At a high clock its lead shrinks.** The board runs at 50 MHz. In simulation, with
  DRAM fixed in nanoseconds, the lead falls from 2.9× at 1 GHz to 1.1–1.2× at 4 GHz:
  the software speeds up with the clock, while the walker waits for DRAM and reads it
  about twice as often, having no cache. A small cache in the walker (16 KiB, as large
  as the CPU's) brings the reads down to the software's level and the lead at 4 GHz
  back to 2.0–2.3× (`docs/structured-memory.md`, steps 7 and 8). What that cache costs
  in energy and area is not measured yet.
- **It loses when its table changes often.** A new version owns the table: the CPU only
  says GET, PUT or DELETE and never touches the table, so nothing has to be handed over.
  In simulation it wins with half the operations writes too: 2.2× at 4 GHz, 4.3× with a
  cache of its own. It also showed that the walker need not run at the CPU's clock, only
  keep up with DRAM: 0.5 GHz is enough (`docs/structured-memory.md`, step 9). It runs on
  the board now, without that cache: on tables of 34 and 272 MiB it is 12–20× faster than
  the best software on one core and 5.4–6.8× faster than on two, with up to half the
  operations writes (`docs/walker-board.md`). It still loses the memory of most deleted
  entries.
- **The walker is only one part.** It lowers the cost on the memory side. The cost of
  choosing inside the CPU core, the finding of chapter 4, has not been touched.

That last point is why the search is not over: the chip we are looking for may not be the
walker, but a CPU that uses the same principle in all of its parts. That is a direction,
not a result.

## Map of the repository

| Chapter | Notes | Code | Status |
| --- | --- | --- | --- |
| 1 | `docs/hop-energy.md`, `docs/cell-simulation.md`, `docs/sram-energy.md` | `rtl/router5.v`, `rtl/ops.v`, `sim/` | Done, its numbers are still used |
| 2 | `docs/cell-rtl.md`, `docs/cell-board.md`, `docs/kernel.md` | `rtl/cell/`, `rtl/board/board_*.v`, `fpga/nexys-video.xdc` | Dropped, kept as evidence |
| 3 | `docs/comparison.md` | `rtl/ref/sys_array.v`, `rtl/ref/rv32_core.v`, `rtl/cell/df_pe.v` | Done; the RV32I core is used again in chapter 5 |
| 4 | `docs/report.md` | `tools/breakdown.py`, `rtl/ref/alu_stage.v` | Main finding |
| 5 | `docs/structured-memory.md` | `rtl/ref/walker.v`, `rtl/ref/kv_walker.v`, `rtl/ref/dcache.v`, `tb/dram_model.v` | Candidate; energy not measured yet |
| 6 | `docs/walker-board.md` | `rtl/board/walk*.v`, `rtl/board/kv_litedram.v`, `fpga/rocket/`, `bench/sweep.c`, `bench/kvstore.c` | Candidate; energy not measured yet |

To check the numbers yourself, start at [VERIFY.md](../VERIFY.md). The tools' original
outputs are in `results/`.
