# What costs energy is deciding, not moving data

December 2026. A copy of the report kept as a Claude document; the numbers
here are the ones the repository's tools produce (see [VERIFY.md](../VERIFY.md)).

## Summary

On a 7 nm chip, most energy is not spent on the wires that carry data to a neighbour. It goes to two places: the machinery that **decides, for every operation, which data to use and where the result goes**, and trips **off the chip to DRAM**.

The main evidence was measured on the ASAP7 (7 nm) standard-cell library, by gate-level netlist simulation:

- One hop to a neighbouring cell costs 135–140 fJ. In an AI workload, hops are at most 5% of the energy.
- A systolic array, whose per-operation decisions are "burned" into its wiring, sits only 17% above a bare MAC: 259 fJ against 221 fJ per MAC. A vector cell that still has a controller per step sits 47% above it (323 fJ).
- A dataflow cell built to replace a CPU uses 2.8–3.7× the energy of an in-order CPU core on the same programs, because every decision becomes an expensive STEER firing.

The common belief that "moving data costs more than computing" still holds. These results sharpen it: in CPUs and GPUs, most of the costly movement happens inside the core (instruction fetch, register file, pipeline), because each operation has to be decided one by one. The rest is DRAM. Taken apart gate by gate, the largest single cost is choosing one item out of many for every operation: the multiplexers that pick an instruction's two operands out of 31 registers use 36% of its energy, three times its ALU.

## The common belief and the question tested

The widely held belief is that moving data costs far more than computing on it. The numbers behind it are strong.

- The widely used 45 nm energy table (Horowitz and colleagues): adding two 16-bit numbers costs 0.18 pJ, reading 16 bits from DRAM 640 pJ, which is 3,556× more ([Pedram et al., Table I](https://ar5iv.labs.arxiv.org/html/1602.04183)).
- Bill Dally, NVIDIA's chief scientist, summed it up in 2023: on-chip communication ±100 fJ per bit per mm, small memories ±50 fJ per bit, an add ±1 fJ per bit. "The cost of an add equals the cost of carrying its data 10 µm" ([Dally, AHA 2023](https://aha.stanford.edu/sites/g/files/sbiybj20066/files/media/file/aha-retreat-2023_dally_keynote_en_eff_ai_hw_0.pdf)).

This is where the sea-of-cells idea came from: if moving data is what costs, build a machine whose data stays next to where it is computed, with no central CPU. This report tests that idea with a sharper question:

> Once the data already sits next to the compute unit, where does the energy still go?

## How it was measured

Every design was measured with the same flow, so differences come from the architecture, not from the measuring tools.

1. **Technology**: the ASAP7 cell library (7 nm, RVT, typical corner).
2. **Synthesis**: Yosys + ABC map the RTL onto ASAP7 gates.
3. **Simulation**: Icarus Verilog runs the gate netlist on a real workload. Its results must match the RTL and the answer computed on a PC.
4. **Energy**: every signal toggle is priced with the cell library's energy tables (`tools/liberty.py`).
5. **SRAM** is not synthesised but priced from CACTI, scaled to 7 nm: 230 fJ per 32-bit read and 540 fJ per 128-bit read from a 16 KiB block. The same price applies to every design.

| Design | Role | Status |
| --- | --- | --- |
| Bare INT8 MAC | AI compute baseline | RTL, measured |
| 32-bit ALU with input and output registers | general-code compute baseline | RTL, measured |
| Sea-of-cells cell (task engine + router) | the sea-of-cells unit | RTL, measured, also run on an FPGA |
| Vector cell (1 controller, 1–16 MAC lanes) | cell variant for AI | RTL, measured |
| 16×16 INT8 systolic array | AI reference | RTL, measured |
| Five-stage in-order RV32I core | CPU reference | RTL, measured on three full programs |
| Scalar dataflow cell | cell for general code | RTL, measured per firing |
| Dataflow graphs of the three programs | sea of cells for general code | **model**: firings and tokens counted from the program trace, costs from the RTL above |

The three general-code test programs are a sort (quicksort of 512 numbers), a hash table (1,024 slots) and a CSV text parser (160 lines), all compiled with GCC 13.2 for RV32I.

## Energy ledger: compute, deciding, memory, network

Once the data sits next to the compute unit, the largest share of energy moves to the cost of deciding: from 7% in the systolic array to 85% in the dataflow cell.

Energy per unit of work, fJ (the report draws this as a stacked bar chart):

| Design | Unit | Compute | Deciding | Data memory | Network | Total | Deciding share |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 16×16 systolic array, batch 64 | per MAC | 221 | 18.8 | 19.5 | — | 259 | 7% |
| Vector cell, 16 MAC lanes | per MAC | 221 | 68.6 | 33.7 | — | 323 | 21% |
| Vector cell, 1 MAC lane | per MAC | 221 | 620.3 | 33.7 | — | 875 | 71% |
| RV32I in-order core | per instruction (sort) | 463 | 1,662 | 66 | — | 2,191 | 76% |
| Dataflow cell, 1 hop | per equivalent instruction (sort) | 463 | 5,484 | 66 | 421 | 6,434 | 85% |

CPU compute = 32-bit ALU with random operands (upper bound). Vector-cell hops (2–15 fJ/MAC) are not included. Measured on ASAP7 7 nm with Yosys, Icarus and `tools/liberty.py`; SRAM from CACTI 16 KiB, scaled; commits `30014c3` and `c8e0735`.

"Deciding" covers everything that is not compute, data memory or network: the per-step controller and accumulators in the cells; instruction fetch, decode, *register file*, pipeline and control in the CPU; STEER firings, copies and token matching in the dataflow cell. For general code the numbers come from the sort program; the hash table and the text parser give a similar split.

## Where exactly, and how

"Deciding" is still a vague word, so the two netlists were taken apart. Every flip-flop was traced back to the register it implements, and every logic gate to the registers it feeds; the energy of each gate in the real simulation was then added to its part (`tools/measure-breakdown.sh`, `tools/breakdown.py`). The largest single cost in both machines is the same thing: a circuit that **chooses one item out of many**, for every operation.

Energy by part of the circuit, fJ (the report draws this as a bar chart). In-order RV32I core, per instruction of the sort program, 2,276 fJ in total:

| Part | Mechanism | fJ | Share |
| --- | --- | --- | --- |
| Pick 2 operands of 31 registers (read muxes) | selecting | 828 | 36% |
| Fetch the instruction (SRAM read) | instruction | 295 | 13% |
| Forwarding muxes + ALU | compute | 273 | 12% |
| Program counter, fetch address | instruction | 269 | 12% |
| Decode: immediate, function, control | instruction | 194 | 9% |
| Register file: hold 31 values, write one | storing and copying | 184 | 8% |
| Copy result into MEM/WB registers | storing and copying | 133 | 6% |
| Data SRAM (loads, stores) | storing and copying | 66 | 3% |
| Load/store address | compute | 34 | 1% |

Dataflow cell, per firing, 3,460 fJ in total:

| Part | Mechanism | fJ | Share |
| --- | --- | --- | --- |
| Pick the task entry, 1 of 32 (56 bits) | selecting | 806 | 23% |
| Pick its operands, 1 of 32 | selecting | 643 | 19% |
| Memory address adder (runs every firing) | compute | 636 | 18% |
| Operand store: write waiting tokens | storing and copying | 546 | 16% |
| ALU + output token | compute | 308 | 9% |
| Ready queue | scheduling and matching | 248 | 7% |
| Presence bits (matching) | scheduling and matching | 177 | 5% |
| Task table: hold the graph | storing and copying | 96 | 3% |

Each part is the flip-flops of one register group plus the logic that computes what they will hold. Clock-gated netlists, ASAP7 7 nm; instruction fetch and data SRAM at 230 fJ per 32-bit access. The simulation has zero delay, so glitches, which multiplexer trees have many of, are not counted. The totals differ from the earlier measurement by 2–5%, within ABC's run-to-run spread.

Follow one instruction, `add x5, x6, x7`, through the in-order core:

1. **Which instruction?** The program counter is incremented and the 32-bit instruction is read from SRAM (295 + 269 fJ).
2. **What does it say?** Decode extracts the immediate, the ALU function and the control bits, and latches them (194 fJ).
3. **Where are its operands?** x6 and x7 must be picked out of 31 registers. Physically that is two trees of multiplexers, each 32 bits wide and 31 inputs deep: about 2,000 gates. The register numbers change with almost every instruction, so a different path through both trees switches every cycle (828 fJ). This is the largest item in the core: three times the ALU.
4. **Compute.** Forwarding muxes and the ALU, on the program's real operands: 273 fJ, less than the 463 fJ measured with random operands.
5. **Carry the result back.** The result is copied into the EX/MEM and MEM/WB registers and written into the register file (133 + 184 fJ).

The operands travel a few tens of micrometres in total. What costs is that they must be **chosen** out of a shared store, **told** by an instruction where to come from and go to, and **copied** stage by stage so that one ALU can serve every instruction in turn. That is the price of generality: the more places a value could come from, the bigger the tree that picks it, and that tree switches on every operation.

The dataflow cell has no program counter and no register file, yet it pays the same price in another form. Each firing picks its task entry out of 32 (806 fJ) and its operands out of 32 slots (643 fJ): 42% of the firing goes to choosing. Matching and the ready queue add 12%. Its memory address adder also runs on every firing, used or not (636 fJ), a fault of this design that clock gating could remove; even without it, choosing stays the largest share.

A systolic array has no such tree. Each processing element takes its operand from one fixed neighbour on one fixed wire, so there is nothing to choose and nothing to tell it. Its "data movement" is one register per hop, which is the 135–140 fJ a hop costs. That is why it reaches 259 fJ per MAC.

So the sharper statement is: **what costs energy is choosing, every operation, one item out of many: the instruction, the register, the task, the operand.** A fixed wire to a neighbour chooses nothing, and it is cheap.

## Four comparisons that support the thesis

In every comparison, the winning design is the one that pays for a decision least often per operation, not the one that moves the least data.

| Comparison | Held equal | Measured result | Meaning |
| --- | --- | --- | --- |
| Vector cell: 1 against 16 MAC lanes per controller | cell, SRAM, AI workload | 875 → 323 fJ per MAC (2.7× less) | one decision for 16 MACs cuts the cost almost threefold; the data did not change |
| Systolic array against the 16-lane vector cell | INT8 MAC, SRAM, workload | 259 against 323 fJ per MAC at batch 64; systolic 2.9× denser | the systolic array has no per-MAC controller: its schedule is burned into the wiring |
| Dataflow cell against the RV32I core | three programs, binaries, SRAM price | cells 2.8–3.7× more energy, ±15× the area | with no program counter, every branch becomes STEERs: 0.6–0.9 STEERs per instruction |
| Inside the RV32I core | one instruction | the ALU with its registers ≤ 463 fJ of ±2.2 pJ per instruction (≤ 21%) | ±76% pays for instruction fetch, decode, *register file*, pipeline and control; ±3% for data in SRAM |

One more number shows that short distances are cheap. One hop to a neighbouring cell, about 100 µm, costs 135–140 fJ per 51-bit flit. In the AI workload, hops add at most 5% of the energy; in the dataflow graphs, about 7%.

## CPU: where the energy of one instruction goes

In a CPU, the part that actually computes takes only 4–21% of the energy per instruction. The rest is spent deciding what to do next and getting its data ready.

Picture a cook who has to read the recipe card before every single stir, fetch the ingredients from the shelf, note where they were, and put them back. The stir takes a moment; the reading and fetching are what wear the cook out. That is a CPU: each instruction is fetched from memory, decoded, its operands read from the *register file*, carried down the pipeline, and its result written back.

| Source | Core | Node | Compute (ALU) share | Where the rest goes |
| --- | --- | --- | --- | --- |
| This measurement | RV32I in-order, 5 stages | 7 nm | ≤ 21% | pipeline logic, decode, *register file*, control ±62%; instruction fetch from SRAM ±14%; data SRAM ±3% |
| [Dally 2008, cited by Keckler](https://images.nvidia.com/events/sc15/pdfs/SC_15_Keckler_distribute.pdf) | embedded in-order | — | 6% | instruction supply 42%, clock + control 24%, data supply 17%, *register file* 11% |
| [Natarajan 2003, cited by Keckler](https://images.nvidia.com/events/sc15/pdfs/SC_15_Keckler_distribute.pdf) | Alpha 21264, out-of-order | — | 4% | clock + pins 45%, *register file* 14%, issue 11%, fetch 11%, rename 10% |
| [Hameed et al., ISCA 2010](https://mast.stanford.edu/pubs/understanding_sources_of_inefficiency_in_general_purpose_chips/paper.pdf) | 4-core CMP running an H.264 encoder | 90 nm | < 10%, even with SIMD | ±140 pJ per instruction; an ASIC is 500× more efficient |
| [Dally 2023](https://aha.stanford.edu/sites/g/files/sbiybj20066/files/media/file/aha-retreat-2023_dally_keynote_en_eff_ai_hw_0.pdf) | ARM A-15, out-of-order | — | a 16-bit add of 32 fJ out of 250 pJ | 99.99% overhead |

Three lessons from CPUs:

- **The smarter the core, the smaller its compute share.** An out-of-order core is faster because it predicts and reorders instructions, but every prediction and reordering is one more decision.
- **Removing instruction fetch alone is not enough.** Hameed et al. found that eliminating all instruction-fetch energy gains less than 2×. What closed the 500× gap to the ASIC were "magic" instructions that do hundreds of operations at once.
- **SIMD helps, but only so far.** SIMD and VLIW gave a 10× speedup, yet the functional units stayed under 10% of the energy, because the operations are small (8–12 bits) next to the cost of steering them.

## GPU: why Tensor Cores and HBM exist

GPUs became the efficiency champions for AI by cutting the cost of deciding, not the cost of moving data. One GPU instruction is shared by 32 threads at once, and a Tensor Core runs hundreds of MACs per instruction.

NVIDIA's own comparison ([Keckler, SC15](https://images.nvidia.com/events/sc15/pdfs/SC_15_Keckler_distribute.pdf)): a Haswell CPU (22 nm) needs about 2 nJ per scalar floating-point operation and 130 pJ with vectors, while a Maxwell GPU (28 nm) needs about 30 pJ. In a latency-optimised core, a 20 pJ FP operation becomes an instruction costing about 1 nJ.

The next step is bigger instructions. Dally's table (45 nm energies; overhead = instruction fetch, decode and operand fetch, about 30 pJ per instruction):

| Instruction | What it does | Compute energy | Overhead relative to compute |
| --- | --- | --- | --- |
| HFMA | one FP16 multiply-add | 1.5 pJ | 2,000% |
| HDP4A | 4-element dot product | 6.0 pJ | 500% |
| HMMA | small matrix multiply (Tensor Core) | 110 pJ | 22% |
| IMMA | integer matrix multiply (Tensor Core) | 160 pJ | 16% |

Source: [Dally, AHA 2023](https://aha.stanford.edu/sites/g/files/sbiybj20066/files/media/file/aha-retreat-2023_dally_keynote_en_eff_ai_hw_0.pdf). The cost of deciding stays at about 30 pJ; what changes is how much work one decision carries. This matches our vector cell (875 → 323 fJ per MAC) and the systolic array.

Once decisions are amortised, what remains in a GPU is **distance**. Dally's figures for one word of data: a local KB-sized SRAM 5 pJ, an MB-sized on-chip SRAM 50 pJ, LPDDR DRAM 640 pJ. A 48 mm round trip across a GPU die costs about 4.8 pJ per bit. That is why GPUs put HBM as close as possible, grow their on-chip caches and redesign data layouts: moving data far really is expensive.

So the common belief is right for **far** movement: across the die (millimetres) and off-chip to DRAM. For **near** movement (micrometres, to a neighbour), the cost is about one add, and what costs is the decision at every operation.

## Conclusions and their limits

"Data movement" in the common belief actually lumps together two things with different causes. Separating them changes what has to be designed.

1. **Computing is cheap.** An INT8 MAC costs 221 fJ, a 32-bit ALU with its registers ≤ 463 fJ (7 nm, measured).
2. **Carrying data to a neighbour is cheap too.** One hop of about 100 µm costs 135–140 fJ, about one operation.
3. **What costs is deciding per operation.** Instruction fetch, decode, *register file*, pipeline and control in a CPU; STEERs and token matching in a dataflow machine; a per-step controller in a cell. In the RV32I core this is ±76% of the energy per instruction, and its largest part is choosing: the read multiplexers of the register file alone take 36%. Instruction and operand fetch are indeed "data movement", but they happen because each operation must be decided on its own.
4. **And carrying data far.** Across the die (±100 fJ per bit per mm) and off-chip to DRAM (640 pJ per word, Dally). This is data movement in the true sense.

The recipe follows: make one decision carry many operations (SIMD, Tensor Cores, systolic arrays, vector lanes); keep data as close as possible; avoid DRAM.

This thesis is **not new** as an idea. Hameed et al. (2010) and Dally ("*do less overhead*") have said it. What this report adds is a measured confirmation at 7 nm with our own designs, and one negative result: a machine with no central CPU that keeps data in place (the dataflow cell) **does not escape** the cost of deciding. It only moves it into STEERs, and ends up 2.8–3.7× less efficient.

Limits of the measurement:

- ASAP7 is a predictive PDK, with no layout and no real wires. ABC synthesis alone varies by ±10–15%.
- SRAM is priced from scaled CACTI, not measured. The price is the same for every design, so the comparison is fair, but the absolute numbers may be off.
- The sea-of-cells side for general code is a model: firings counted from program traces, costs from RTL.
- The RV32I core and the dataflow cell are first designs by the same author. No out-of-order core has been measured here.
- Three small programs, with no cache misses. The ALU energy was measured with random operands, so its share is an upper bound.
- The GPU and DRAM figures come from NVIDIA presentations (partly at 45 nm), not from our measurements.

Not yet proven: whether keeping weights in the SRAM of many tiles, so DRAM is never touched, beats an accelerator that fetches weights from DRAM at the system level. That is the next test.

## What this means for the sea of cells: a hybrid tile

The sea of cells continues as a **hybrid tile** designed from this thesis, with one system-level gate that decides its fate.

| Principle | Form in the tile |
| --- | --- |
| One decision for many operations | a small output-stationary array (for example 8×8): accumulators stay in PE registers, with no RAM read-write per MAC |
| General code on the cheapest controller | an in-order RV32 core (784 µm², ±2.2 pJ per instruction, measured), not a dataflow graph |
| The core steers blocks, not elements | one core instruction triggers thousands of MACs, so ±2 pJ per instruction is amortised |
| Data stays where it is cheapest | weights in tile SRAM, not DRAM; activations pass between neighbours (135–140 fJ per hop) |
| Isolation is kept | region tags, budgets and scrub from the space-arranging kernel (±1% energy per MAC) |

The gate for the next stage: one AI model whose weights do not fit in a single accelerator, measured three ways (systolic array + DRAM, hybrid tiles with weights spread across their SRAM, CPU). If the hybrid tiles are not better per watt and per mm² at the system level, the sea-of-cells concept is closed with a final report.

Tiles like this are already known in industry, for example Tenstorrent and Cerebras. Novelty, if any, can only come from the system side: the space-arranging kernel, and weights that never leave for DRAM.

## Appendix: measured numbers and sources

All numbers below were measured on ASAP7 7 nm with the same flow. Commits `30014c3` (stage 6B), `c8e0735` (bare ALU) and `cac5e67` (stage 6A) of this repository; details (in Indonesian) in `docs/pembanding.md` and `docs/kernel.md`. [VERIFY.md](../VERIFY.md) gives the command behind each number, and `results/` the outputs it gave here.

| Measurement | Value | Tool |
| --- | --- | --- |
| Bare INT8 MAC | 221 fJ | `tools/measure-energy.sh` |
| 32-bit ALU + input/output registers, random operands | 463 fJ per operation, 104 µm² | `tools/measure-alu.sh` |
| Vector cell, L = 1 / 4 / 8 / 16 lanes | 875 / 444 / 370 / 323 fJ per MAC (including 34 fJ SRAM) | `tools/measure-cell.sh` |
| 16×16 systolic array, batch 4 / 16 / 64, clock-gated | 463 / 303 / 259 fJ per MAC | `tools/measure-sys.sh` |
| Cell router hop, full load | 135–140 fJ per 51-bit flit | `tools/measure-cell.sh` |
| RV32I core, clock-gated, three programs | 1.77–1.83 pJ logic + 0.29–0.36 pJ SRAM per instruction; IPC 0.78–0.81; 784 µm² | `tools/measure-rv32.sh` |
| Dataflow cell, clock-gated | 3,544 fJ per firing; 1,842 µm² for 32 nodes | `tools/measure-dfpe.sh` |
| Dataflow graphs, 1 hop per token | 1.5–1.9 firings per instruction; energy 2.8–3.4× the RV32I | `tools/compare-b.py` |
| 16 KiB SRAM, scaled to 7 nm | 230 fJ per 32 bits, 540 fJ per 128 bits | CACTI, `docs/energi-sram.md` |

External sources (opened directly):

- [Dally, "Energy Efficiency and AI Hardware", Stanford AHA Retreat, 31 August 2023](https://aha.stanford.edu/sites/g/files/sbiybj20066/files/media/file/aha-retreat-2023_dally_keynote_en_eff_ai_hw_0.pdf)
- [Keckler, "Energy-Efficient Architectures for Exascale Systems", SC15](https://images.nvidia.com/events/sc15/pdfs/SC_15_Keckler_distribute.pdf)
- [Hameed et al., "Understanding Sources of Inefficiency in General-Purpose Chips", ISCA 2010](https://mast.stanford.edu/pubs/understanding_sources_of_inefficiency_in_general_purpose_chips/paper.pdf)
- [Pedram et al., "Dark Memory and Accelerator-Rich System Optimization", Table I](https://ar5iv.labs.arxiv.org/html/1602.04183)
