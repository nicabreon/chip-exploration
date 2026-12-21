# Cell simulator: hops per operation (stage 2)

## Question

Stage 1 showed that one hop between cells costs roughly as much as one 32-bit addition.
So this concept only saves energy if the values that are moved are used many times
before they move again. Stage 2 counts how many hops are really needed per operation
(h) on four kinds of work from the concept document, and then what part of the energy
is spent on communication.

The gate proposed in stage 1: a communication share ≤ 25% for AI work.

## Simulator

The code is in `sim/`, in Rust without external libraries. Run `tools/measure-sim.sh`;
it finishes in about 4 seconds.

- **A program** is a dataflow graph. Every node is already placed in a cell. The
  placement is written by hand per workload, not yet by a compiler.
- **Every cycle:**
  - each cell runs at most one node whose inputs are complete;
  - each link between neighbours moves at most 32 bits per direction.
- **A value used in many cells** is sent as one XY multicast tree, so every link in
  that tree is crossed once.
- **Every result is checked:**
  - the output values are compared with a reference answer computed separately from the
    graph (the FFT is compared with a direct DFT);
  - the number of hops is compared with its formula.

  If anything is off, the sweep stops. Everything matches exactly.
- **The tests in `sim/tests/sim.rs`** check:
  - the multicast tree;
  - one hop per cycle;
  - the link width for 8-, 32-, and 64-bit values;
  - the correctness of all four workloads;
  - the same results on every run.
- **Energy** uses the stage 1 figures at a 100 µm wire:
  - one hop of a 32-bit flit = 293 fJ;
  - `add32` = 256 fJ, `mac8` = 221 fJ, `mac32` = 937 fJ;
  - half an FFT butterfly is counted as 2 `mac32` + 1 `add32`. This figure is derived,
    not measured.

## Results (measured in the simulator)

The "communication share" column = hop energy / (hop energy + operation energy). The
energy of the local SRAM is not counted; see the limits below.

### Elementwise: `y = a·x + b`, 1,024 elements per cell

| Mesh | h (flits/operation) | Communication share | ALU busy |
| --- | --- | --- | --- |
| 4×4 | 0.0018 | 0.1% | 99% |
| 32×32 | 0.0020 | 0.1% | 94% |

Only `a` and `b` move, once to every cell.

### Reduction: the sum of all elements, 1,024 elements per cell

| Mesh | h | Communication share | ALU busy |
| --- | --- | --- | --- |
| 4×4 | 0.0009 | 0.1% | 99% |
| 32×32 | 0.0010 | 0.1% | 89% |

One partial sum per cell, one hop each.

### AI layer: `Y = W·X`, INT8, stationary weights, 512×512, batch 4

| Mesh | Weight block per cell | Weights per cell | h | Communication share | ALU busy |
| --- | --- | --- | --- | --- | --- |
| 2×2 | 256×256 | 64 KiB | 0.0024 | 0.3% | 100% |
| 8×8 | 64×64 | 4 KiB | 0.017 | 2.2% | 100% |
| 32×32 | 16×16 | 256 B | 0.071 | 8.6% | 92% |
| 64×64 | 8×8 | 64 B | 0.137 | 15.2% | 61% |

By the same formula (checked to be exactly equal to the simulator), the share depends
only on the size of the weight block per cell, not on the width of the mesh:

| Weight block per cell | Weights per cell | h | Communication share |
| --- | --- | --- | --- |
| 4×4 | 16 B | 0.31 | 29% |
| 8×8 | 64 B | 0.16 | 17% |
| 32×32 | 1 KiB | 0.039 | 4.9% |
| 128×128 | 16 KiB | 0.0098 | 1.3% |

### Radix-2 FFT, 65,536 complex points of 64 bits

| Mesh | Points per cell | h | Communication share | ALU busy | Links busy |
| --- | --- | --- | --- | --- | --- |
| 4×4 | 4,096 | 0.75 | 9.4% | 89% | 22% |
| 8×8 | 1,024 | 1.75 | 19.4% | 62% | 31% |
| 16×16 | 256 | 3.75 | 34.1% | 35% | 36% |
| 32×32 | 64 | 7.75 | 51.6% | 19% | 37% |

The formula for wider meshes, 64 points per cell. The express path column only counts
the wire energy per cell distance, without the routers in the cells that are passed.
The repeaters and the routers at the ends of the path are not yet counted, so that
column is an assumption.

| Mesh | h | Share, ordinary hops | Share, express path |
| --- | --- | --- | --- |
| 64×64 | 14 | 66% | 37% |
| 256×256 | 46 | 87% | 66% |
| 1024×1024 | 157 | 96% | 87% |

## What it means

1. **The proposed gate for AI is passed by a wide margin.** The communication share is
   below 25% as soon as each cell holds an 8×8 weight block (64 B). The concept
   document speaks of tens of KiB per cell. With 16 KiB, the share is about 1%. The
   traffic is dominated by the 32-bit partial sums that are added along the row, not by
   the 8-bit activations.
2. **Elementwise work and reductions are practically free of communication** (0.1%).
   This agrees with principle 1: large data stays still.
3. **The FFT and similar work do not suit a region as wide as a wafer.**
   - Their communication share rises with the width of the mesh, not with the data per
     cell: every point has to cross a distance of (width − 1) in x and in y.
   - At 32×32 cells, half the energy goes to communication; at 1024×1024, 96%.
   - Express paths lower it, but their wires are still as long as the distance
     travelled.
   - Two consequences for the space-arranging kernel: work like this needs to be given a
     compact and small region, and its cost needs to be reported plainly, not promised
     to be economical. The concept document did already say "still expensive". Now there
     are figures for it.
4. **It is time, not energy, that suffers first with small blocks.**
   - ALU busy drops to 61% (AI, 8×8 block) and 19% (FFT, 64 points per cell).
   - The links are not full (37% at the busiest). The cause is the latency of the
     reduction chain and of FFT stages that wait for each other, not the link width.

## Limits and assumptions

| Item | Status | Consequence |
| --- | --- | --- |
| Local SRAM read energy | Not counted in the tables of this document. Now computed with CACTI; see `docs/sram-energy.md` | Weight reads add about 13% to the energy of an AI layer; the communication share drops slightly (1.3% → 1.1% at 16 KiB) |
| Energy of the dataflow trigger (the table of waiting tokens) | **Not counted** | A real dataflow machine pays for token matching per operation; this needs to be measured in the stage 3 RTL |
| Placement | Written by hand, close to ideal | A real compiler can be worse |
| Router queues | Unbounded; the deepest is 4,096 values (FFT 4×4) | The energy does not change; the cycles can be longer with real flow control |
| 8-bit values | Taken to share flits perfectly | Activation hops are slightly underestimated |
| AI layer activations | Taken to be already in the top row | The next layer can use an alternating orientation (weights transposed) so that the outputs in column 0 directly become its inputs; not yet simulated |
| Express path | Only in the formula, not in the simulator | See the assumption above |
| One operation per cell per cycle, XY routes only | Simplification | — |
| Energy per operation and per hop | From stage 1 (ASAP7, random data, 0.2 fF/µm wire assumed) | All the limits of stage 1 carry over |

## Next steps

- **Local SRAM read energy.** This is the largest gap. The options: CACTI (an
  analytical model) or an open SRAM compiler. Both need to be downloaded, so ask the
  owner first.
- **Stage 3, the RTL of one cell.** It contains an ALU, a dataflow trigger, and a
  router with one register stage and clock gating. Its energy is measured with the
  stage 1 tools and its behaviour is compared with this simulator.
