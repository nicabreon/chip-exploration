# Stage 6: empirical comparison

## Result A: AI layers, vector cell against systolic array (measured)

The vector cell against the systolic array: **a tie in energy at medium batches,
the systolic array more economical and much denser at large batches, the cell wins at
small batches.** At the level of the compute unit, the cell does not beat a
specialised accelerator.

The same measurement for both: ASAP7 RVT TT, yosys + abc, netlist simulation in
iverilog, energy from `tools/liberty.py`; a 128-bit SRAM read 540 fJ (CACTI
16 KiB, 7 nm scaling assumed). The best clock mode of each: cell `sleep`
(the block sleeps when idle), systolic `gated`.

| Candidate | MAC/cycle | Utilisation | fJ/MAC logic | fJ/MAC SRAM | **fJ/MAC** | Logic area | **MAC/cycle per mm²** |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Cell L = 1 (engine + router) | 0.96 | 96% | 841 | 34 | **875** | 1,501 µm² | 640 |
| Cell L = 4 | 3.5 | 87% | 410 | 34 | **444** | 1,642 µm² | 2,110 |
| Cell L = 8 | 6.1 | 77% | 336 | 34 | **370** | 1,843 µm² | 3,330 |
| Cell L = 16 | 10.0 | 62% | 290 | 34 | **323** | 2,223 µm² | **4,490** |
| Systolic 16×16, batch 4 | 34 | 13% | 436 | 27 | **463** | 16,800 µm² | 2,030 |
| Systolic 16×16, batch 16 | 114 | 44% | 282 | 21 | **303** | 16,800 µm² | 6,770 |
| Systolic 16×16, batch 64 | 217 | 85% | 240 | 20 | **259** | 16,800 µm² | **12,920** |

- Cell: the engine from `LANES="1 4 8 16" tools/measure-cell.sh`, plus the router's
  316 µm² for area. The router's hop energy is not included yet (estimate +2 to
  +15 fJ/MAC, depending on the mapping).
- Systolic: `tools/measure-sys.sh` (`rtl/ref/sys_array.v`), 4 weight tiles per
  batch size, including the skew registers. SRAM is counted for the weight rows,
  input vectors and results (read and write, 4 per row).
- Without clock gating, systolic is 1,103 / 448 / 307 fJ/MAC (batch 4 / 16 / 64).
- The area does not include SRAM: the cell carries 16 KiB per cell, the systolic array
  also needs buffers outside the array.
- The frequency has not been measured yet (there is no STA for ASAP7 yet); MAC/cycle
  per mm² assumes the same frequency.
- **Synthesis noise:** the rewritten L = 1 engine gives 841 fJ, while
  the v0.2 cell with the same logic measured 992 fJ. A difference below ±15%
  is treated as a tie.

How to read it:

| Batch | Energy | Density |
| --- | --- | --- |
| 4 | cell 1.4× more economical | cell 2.2× denser |
| 16 | tie (323 against 303 fJ) | systolic 1.5× denser |
| 64 | systolic 1.25× more economical | systolic 2.9× denser |

1. One controller for 16 MACs cuts the energy per MAC from 875 to 323 fJ
   (2.7×) and the area per MAC 11×. The lever noted in stage 3 is confirmed.
2. The L = 16 cell uses only 62% of its lanes: each token needs ≈2 cycles of
   dispatch for 4 cycles of work. Overlapping dispatch is
   the next improvement.
3. Half of the cell's area is the cost of flexibility (task table, triggers, router,
   tags, budgets). The advantage of a sea of cells for AI, if there is one, must come
   from the system level: weights that stay in SRAM without DRAM, small batches, and
   many isolated programs. That has not been measured yet.

Vector cell: parameter `L` in `rtl/cell/cell_engine.v`. It passes the functional test
with the same checksum for L = 1, 2, 4, 8, 16. The conditions: n is a multiple of
L, and the initial accumulator and the weight address are aligned to L. The mesh and
the board still use L = 1.

## Result B: decision-heavy code, dataflow cell against in-order CPU

For sorting, hash tables and text parsing, **the sea of cells uses
2.8–3.7× the energy and ±15× the logic area of a simple in-order RV32I core, at
a speed from equal (1 hop per token) to 1.5× slower (2
hops).** This is the measured answer to open question 5 in the concept
document: the general-purpose part of the concept, in the form of dataflow cells, is
more wasteful than an ordinary CPU.

### How it was measured

- Programs: `bench/sort.c` (quicksort of 512 numbers), `bench/hash.c` (hash
  table of 1024 slots, 512 inserts, 1024 lookups), `bench/parse.c` (CSV of 160 lines).
  RV32I without multiply/divide, `-O2`, GCC 13.2. The checksum of the PC version is
  the answer that must be the same on every machine.
- **CPU**: `rtl/ref/rv32_core.v`, five stages IF ID EX MEM WB, newly written
  for this comparison: full forwarding, branches resolved in EX and
  predicted not taken, a register file made of flip-flops. Measured like the
  systolic array (`tools/measure-rv32.sh`): ASAP7 netlist, simulation of the whole
  program, energy from toggles. Every instruction fetch, load and store is
  priced as one 32-bit read of a 16 KiB SRAM (230 fJ), as an L1 cache that
  always hits.
- **Cell**: two parts.
  1. The cost of one node firing is measured on the RTL `rtl/cell/df_pe.v`: a scalar
     dataflow cell with 32 task slots, an operand store, a ready
     queue, ALU, STEER, LOAD/STORE. This cell runs a loop graph
     (`tb/tb_df_pe.v`, 20 firings per iteration) in the ASAP7 netlist
     (`tools/measure-dfpe.sh`).
  2. The number of firings, tokens and the time of each program are computed by
     `tools/dfmodel.py`. This tool runs the same binary instruction by
     instruction and treats it as a graph:
     - each instruction is one firing; unconditional jumps are free;
       constants are folded into immediates;
     - a value that crosses a branch passes through one STEER per branch region
       (up to its immediate post-dominator), as in steer-based dataflow
       machines;
     - a value that is read more than twice needs copy nodes (a cell has
       two destinations);
     - memory is in program order through one port, without speculation.

  The model's checksum is the same as that of the original program, and its
  instruction count is the same as `instret` of the RTL core.
- Cell energy = firings × 3,544 fJ + tokens × hops × 140 fJ (router
  v0.2, `docs/kernel.md`) + memory operations × 230 fJ. There is no instruction
  fetch: the graph stays in the cells.

### Results (both clock-gated; `python3 tools/compare-b.py`)

| Program | Machine | Cycles | Relative time | Operations | nJ | Relative energy | Logic area |
| --- | --- | --- | --- | --- | --- | --- | --- |
| sort | RV32I in-order | 85,093 | 1.00 | 66,355 instructions | 145 | 1.00 | 784 µm² |
| sort | cell, 1 hop | 65,278 | 0.77 | 111,347 firings (38,438 STEER) | 427 | **2.94** | 12,949 µm² (6 cells) |
| sort | cell, 2 hops | 93,211 | 1.10 | same | 455 | 3.13 | same |
| hash | RV32I in-order | 54,843 | 1.00 | 44,630 instructions | 93 | 1.00 | 784 µm² |
| hash | cell, 1 hop | 54,994 | 1.00 | 67,887 firings (21,866 STEER) | 257 | **2.76** | 10,790 µm² (5 cells) |
| hash | cell, 2 hops | 80,450 | 1.47 | same | 272 | 2.93 | same |
| parse | RV32I in-order | 208,708 | 1.00 | 165,960 instructions | 344 | 1.00 | 784 µm² |
| parse | cell, 1 hop | 203,848 | 0.98 | 313,353 firings (146,343 STEER) | 1,186 | **3.44** | 12,949 µm² (6 cells) |
| parse | cell, 2 hops | 295,477 | 1.42 | same | 1,258 | 3.66 | same |

Basic figures:

| Measure | RV32I | Cell `df_pe` |
| --- | --- | --- |
| Logic energy | 1.41–1.45 pJ/cycle; 1.77–1.83 pJ/instruction (IPC 0.78–0.81) | 3.54 pJ/firing (0.62 firings/cycle) |
| Without clock gating | 3.44–3.59 pJ/instruction | 12.0 pJ/firing |
| SRAM | 0.29–0.36 pJ/instruction (fetch + load/store) | load/store only |
| Flip-flops | 1,301 | 4,217 (task table 1,792 bits, operands 2,048 bits) |
| Area | 784 µm² for one core | 1,842 µm² + router 316 µm² per 32 nodes |

### Why the cell loses

1. **More work.** Without a program counter, every value that lives
   across a branch must be STEERed. The result is 1.5–1.9 firings per CPU
   instruction; in the text parser, STEER alone is almost equal to the number of
   instructions.
2. **Each firing is more expensive.** One firing (3.5 pJ) is expensive because
   the node reads a 56-bit table entry and two operands from a 32-slot store,
   then writes a token to the store again. The CPU reads a smaller register
   file and pays 230 fJ for an instruction fetch from SRAM.
3. **The program must stay in the cells.** 135–192 static nodes fill 5–6 cells.
   The CPU keeps the same 120 instructions in SRAM, 480 bytes.
4. **Speed does not help.** Without speculation, decisions wait for
   predicates. The cell only equals the in-order core when a token averages 1
   hop, and an out-of-order core is faster still.

For its energy to equal the in-order core, one firing must be ≤ ±1 pJ, or
3.5× more economical than `df_pe`. To come close to that number, the table and the
operands must move to SRAM (with the CPU given the same treatment), and
STEER must be cut with a real dataflow compiler. The area would still
lose by far.

### The balance: how much actually computes

`rtl/ref/alu_stage.v` is only the ALU of the RV32I core, between input and
output registers. Measured (`tools/measure-alu.sh`) with random functions and 32-bit
operands, the result is 463 fJ per operation and 104 µm². That is an upper bound,
because program data changes less. Of the ±2.2 pJ per RV32I instruction, computing is at
most 21%, data in SRAM ±3%, and ±76% is the cost of deciding: instruction
fetch, decode, register file, pipeline and control. In the dataflow cell,
the share of deciding is ±85%.

The report "What costs energy is deciding, not moving data" (`docs/report.md`)
summarises stages 1–6 with CPU and GPU numbers from published
sources; `VERIFY.md` maps each of its numbers to the command that produces it.

### Limits of this measurement

- The cell side is a **model with measured costs**, not a complete mesh of dataflow
  cells in RTL. The cost per firing comes from RTL; the counts come from the
  program's trace.
- The model favours the cell in several ways:
  - unlimited cells, with no queues in the router;
  - copy nodes with no extra time;
  - 1 hop per token in the best rows.
- The model disfavours the cell in other ways:
  - its graph is derived from a binary allocated for CPU registers,
    not from a dataflow compiler;
  - memory is fully ordered.
- Both RTL designs are first designs by the same author, with
  flip-flop storage. The CPU energy does not include cache misses yet; for
  programs this small there are indeed none.
- An out-of-order core (BOOM) has not been measured yet.

## Original plan

## The questions

A sea of cells is only worthwhile if its performance per watt and per mm² of silicon is
better than the best that already exists. There are two questions, and each
can kill the concept:

| | Question | Reference |
| --- | --- | --- |
| A | Does the sea of cells win in its own best case, AI layers? | TPU-style INT8 systolic array |
| B | Can decision-heavy programs (sorting, hash tables, parsers) run economically as a graph? | RISC-V core, in-order (most economical) and out-of-order (fastest) |

The references are written or synthesised by ourselves and measured with the same flow
as the cell: ASAP7 7 nm, gate netlist, activity from simulation, SRAM from
CACTI. Published numbers cannot be compared directly, because the process, precision
and measurement method differ. Those numbers are used as a sanity check.

Result B is drawn as a graph, not one number: energy per task (and area)
against time per task. The sea of cells passes if its point is to the lower left of the
line between the in-order and out-of-order cores.

## Published evidence (read 2026-12-16)

| Source | How it was measured | Findings |
| --- | --- | --- |
| [Zaruba and Benini, Ariane (CVA6) in GF 22FDX](https://arxiv.org/abs/1904.05442) | silicon, measured on a tester | 51.8 pJ per instruction for a mixed load including cache; 21.6 pJ for ALU instructions only; the instruction cache is the largest part (≈26%). Up to 1.7 GHz |
| [Fu et al., CF'25: CVA6, CVA6S+, C910 in GF22FDX](https://arxiv.org/html/2505.24363v1) | post-layout netlist simulation, not silicon | Average IPC: in-order 0.70, in-order superscalar 0.94, out-of-order C910 1.61. According to its authors, C910 is competitive in GOPS/W, contradicting the view that OoO must waste energy. The GOPS/W numbers are only in a figure that has not been read yet |
| [Azizi et al., ISCA 2010](https://www.seas.upenn.edu/~leebcc/documents/azizi2010-isca-opt.pdf) | design and circuit models | optimised dual-issue in-order and dual-issue out-of-order cores cover most of the best energy–performance line, within 3% of optimal |
| [Blem et al., HPCA 2013, "Power Struggles"](https://research.cs.wisc.edu/vertical/wiki/index.php/Isa-power-struggles) | power measured on real ARM and x86 processors | the ISA does not determine efficiency; the microarchitecture does |

What this means for the sea of cells:

- Out-of-order is not automatically less economical. So reference B must include
  both.
- One 64-bit CPU instruction at 22 nm ≈ 20–50 pJ (silicon), and most of it is
  not for the computation: instruction fetch, cache and virtual memory. One MAC
  of the v0.2 cell with its controller ≈1 pJ at ASAP7 7 nm (model). The processes
  differ, so this is not a comparison yet. But the gap is large enough to be worth
  measuring fairly.

## The plan

1. **A: vector cell.** One controller for 4, 8 or 16 MACs per cycle,
   weights read wide from SRAM. Measure pJ/MAC and MAC/mm², including SRAM and
   hops.
2. **A: reference.** A 16×16 INT8 systolic array written by ourselves, with
   the same AI layers.
3. **B: in-order core.** A five-stage RV32I written by ourselves, measured in
   ASAP7 on sorting, hash tables and parsers.
4. **B: out-of-order core.** Synthesise an open core (for example BOOM) to ASAP7.
   This needs a download of third-party code, so it waits for the owner's permission.
5. **B: sea of cells.** Compare, STEER, MERGE and LOAD/STORE nodes in the simulator;
   the same programs mapped as graphs.
