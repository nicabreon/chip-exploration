# What costs energy is deciding, not moving data

Measurements behind one claim: on a 7 nm chip, carrying data to a neighbour
is cheap (about one add), while the machinery that decides, for every
operation, which data to use and where the result goes is expensive. So are
long trips across the die and off-chip to DRAM.

This repository explores chip concepts: build an idea, measure it, then keep
or drop it. The final concept has not been found yet. So far:

- **A sea of small cells** without a central CPU: works on an FPGA, but
  dropped, because its dataflow cells used 2.8–3.7× the energy of a simple
  in-order core.
- **A memory-side walker**, the current candidate: a small unit beside the
  DRAM controller that is told the shape of a data structure once and then
  follows hash chains and lists, or sums table rows, for many requests. On an
  FPGA board running Linux it answers hash lookups in a 544 KiB table
  7.2–8.1× faster than the best software on the same core, handing the table
  over included ([docs/papan-rocket.md](docs/papan-rocket.md), in Indonesian).
  Its energy on the board has not been measured.

- **Report:** [docs/report.md](docs/report.md) (English).
- **How to check every number:** [VERIFY.md](VERIFY.md).
- **Outputs the tools gave here:** [results/](results/).

The evidence comes from a research project called *lautan sel* ("sea of
cells"): a processor concept with no central CPU, made of many small cells
that each hold memory and compute and talk only to their neighbours. To test
it, the cell, a vector variant of it, a systolic array, an in-order RV32I
core and a dataflow cell were written in Verilog and measured the same way:
synthesis onto the ASAP7 7 nm standard-cell library, gate-level simulation
of real workloads, and energy from every toggle.

## Main results (measured, ASAP7 7 nm)

| | Energy | Deciding share |
| --- | --- | --- |
| 16×16 systolic array, batch 64 | 259 fJ per MAC | 7% |
| Vector cell, 16 MAC lanes per controller | 323 fJ per MAC | 21% |
| Vector cell, 1 MAC lane | 875 fJ per MAC | 71% |
| In-order RV32I core (sort program) | 2.19 pJ per instruction | 76% |
| Dataflow cell, 1 hop per token (sort program) | 6.43 pJ per equivalent instruction | 85% |

A bare INT8 MAC costs 221 fJ, the core's ALU with its registers at most
463 fJ, and one 100 µm hop between cells 135–140 fJ. The limits of these
measurements (predictive PDK, no layout, SRAM priced from CACTI, a model for
the dataflow graphs) are listed in the report.

## Stages of the project

| Stage | What | Result |
| --- | --- | --- |
| 1 | Energy of one hop between cells against one operation | one 100 µm hop ≈ 1.15× a 32-bit add, 1.3× an INT8 MAC |
| 2 | Cell simulator in Rust, four workloads | AI communication ≤ 25% from 8×8 weight blocks per cell (≈1% at 16 KiB); wafer-wide FFT dominated by communication |
| 2b | Local SRAM read energy (CACTI 22 nm, scaled to 7 nm) | wide weight reads ≈ 13% of AI energy; a hop ≈ 1.3–2.2× a local 32-bit read |
| 3 | RTL of one cell, checked against the simulator | RTL mesh up to 8×8 matches the simulator exactly; hop 135–184 fJ; MAC with controller 878 fJ (4× bare); block clock gating essential |
| 4 | Cell mesh on an FPGA (Nexys Video, Artix-7) | 4×4 at 50 MHz and 7×7 at 40 MHz run AI layers on the board without error, cycle-exact with the simulator |
| 5 | Mini space-sharing kernel | region tags, MAC budgets and scrub for ≈1% energy per MAC; 8×8 scenario passes on the board, 12,975 runs without error |
| 6 | Cells against references written here | AI: vector cell ties a systolic array at batch 16, loses at batch 64 (1.25× energy, 2.9× density). Decision-heavy code: dataflow cells use 2.8–3.7× the energy and ±15× the logic area of an in-order RV32I core. No out-of-order core measured |
| 7 | Memory that knows its data: a walker beside the DRAM controller follows hash chains for the core | in simulation 2.9× faster than the best software (AMAC) on an RV32I core; on the board, beside a 64-bit Rocket core under Linux, 5.0× faster than the best software for a batch of 2,048 lookups, including handing a freshly built table over from the CPU's cache (7.1× without). Beside an out-of-order core (NaxRiscv) the gain is the same, 5.4–5.7×. Over table sizes from 4 KiB to 8.5 MiB and chains of 1.4 to 29 nodes it is 3–11× once the core reads the answers in a better way (7.2–8.1× for the 544 KiB table); the walker loses when the table changes more often than about every 64–128 lookups. Other work, handover included: walking long lists 2.7–10×, summing rows of an embedding table 2.4–5.4×. Energy not measured yet |

The stage notes in `docs/` (other than the report) are in Indonesian; the
code, comments, commit messages and these English files are enough to check
the numbers.

## Layout

| Folder | Contents |
| --- | --- |
| `rtl/` | Verilog-2005: `rtl/cell` the cells and mesh, `rtl/ref` the reference designs (systolic array, RV32I core, bare ALU) and the walker, `rtl/board` the FPGA designs |
| `tb/` | Icarus Verilog testbenches |
| `bench/` | the test programs: sort, hash table and CSV parser for RV32I; the DRAM programs for RV32I and for Linux on the board |
| `sim/` | cell simulator (Rust, no external crates) |
| `tools/` | measurement and test scripts, the Liberty energy counter, the dataflow model |
| `fpga/` | Nexys Video pin constraints; `fpga/rocket` what LiteX, rocket-chip and Buildroot need for the Rocket SoC |
| `docs/` | the report and the stage notes |
| `results/` | outputs of the measurement scripts on the author's machine |

## Licence

Apache License 2.0 ([LICENSE](LICENSE)); third-party notes in [NOTICE](NOTICE).
