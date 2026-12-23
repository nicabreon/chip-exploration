# Chip exploration

This repository is a search for a better chip concept: build an idea, measure it
against strong opponents, then keep it or drop it. **The final concept has not been
found yet.** Ideas that failed are kept on purpose, with their code and numbers, so
that nobody has to walk the same road again.

## The story so far

1. **It started from a common belief:** computing is cheap, moving data is
   expensive. If so, the best chip is one whose data stays where it is. That gave
   the *sea of cells* (*lautan sel* in Indonesian): many small cells, each with its
   own memory and compute, no central CPU, talking only to their neighbours.
2. **It worked.** A hop to a neighbour costs about as much as one add, and 49 cells
   ran an AI layer 2.7 million times on an FPGA without an error.
3. **It lost.** Against a systolic array it used 1.25× the energy at large batches;
   on general code, dataflow cells used 2.8–3.7× the energy of a simple in-order
   CPU core. The cells were dropped.
4. **Losing showed why.** What costs energy is not carrying data to a neighbour but
   *deciding*, for every operation, which data to use and where the result goes:
   about 76% of an instruction's energy in that CPU core. The other large cost is
   the long trip to DRAM. Hence the rule used since then: **decide once, for many
   operations.**
5. **The same rule, applied to memory, gave the walker.** The walker is a
   *memory-side traversal engine*: a small unit beside the DRAM controller that is
   told the shape of a data structure once and then follows it for many requests,
   through hash chains and lists or summing table rows. (It is not a page table
   walker, which translates addresses.)
6. **The walker held up on real hardware.** On an FPGA running Linux it answers hash
   lookups in a 544 KiB table 7.2–8.1× faster than the best software on the same
   core, handing the table over included. It loses when the table changes more
   often than about every 64–128 lookups.

**Where this stands:** the walker is the strongest candidate so far, not the answer.
Its energy on the board has not been measured, and it does nothing yet about the cost
of deciding inside the CPU core itself. The board runs at 50 MHz; in simulation with
DRAM fixed in nanoseconds, its lead shrinks as the clock rises, from 2.9× at 1 GHz
to 1.1–1.2× at 4 GHz, because it reads DRAM about twice as often as the software
(`docs/structured-memory.md`, step 7). A 16 KiB cache in the walker brings its reads
down to the software's level and the lead at 4 GHz back to 2.0–2.3× (step 8); its
energy and area are not measured yet. A version that owns its table and does the
writes too (step 9) no longer loses when the table changes. In simulation, with half
the operations writes, it is 2.2× faster than the best software beside a 4 GHz core,
4.3× with that cache, with the walker itself at only 0.5 GHz. On the board, at 50 MHz
and without that cache, it is 12–20× faster than one core on tables of 34 and 272 MiB with
0 to 50% writes, and 5.6–8.1× faster than two out-of-order cores with a shared 512 KiB L2.
It does not yet reuse the memory of most deleted entries.

## Where to read on

- **The full story**, with why each step led to the next and which files belong to
  it: [docs/story.md](docs/story.md).
- **The energy finding** (steps 1–4): [docs/report.md](docs/report.md), "What costs
  energy is deciding, not moving data".
- **The walker on the board** (step 6): [docs/walker-board.md](docs/walker-board.md).
- **In a real program:** [docs/valkey-plan.md](docs/valkey-plan.md). Measured first in
  Valkey, a fork of Redis: the part the walker could take over is only 7–19% of the
  server's time, so it could make it at most 1.07–1.24× as fast. Then in the database
  DuckDB ([docs/hashjoin-share.md](docs/hashjoin-share.md)): 44–64% of queries that only
  join, but 12–16% of the TPC-H queries, at most 1.13–1.19×. Not built into either.
- **How to check every number:** [VERIFY.md](VERIFY.md); the outputs the tools gave
  here are in [results/](results/).

The energy numbers were all measured the same way: designs written in Verilog,
synthesised onto the ASAP7 7 nm standard-cell library, simulated at gate level on
real workloads, with energy counted from every toggle.

## Energy results (measured, ASAP7 7 nm)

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
| 7 | Memory that knows its data: a walker beside the DRAM controller follows hash chains for the core | in simulation 2.9× faster than the best software (AMAC) on an RV32I core at 1 GHz, 1.1× at 4 GHz, 2.0× there with a 16 KiB cache of its own; on the board, beside a 64-bit Rocket core under Linux, 5.0× faster than the best software for a batch of 2,048 lookups, including handing a freshly built table over from the CPU's cache (7.1× without). Beside an out-of-order core (NaxRiscv) the gain is the same, 5.4–5.7×. Over table sizes from 4 KiB to 8.5 MiB and chains of 1.4 to 29 nodes it is 3–11× once the core reads the answers in a better way (7.2–8.1× for the 544 KiB table); the walker loses when the table changes more often than about every 64–128 lookups. Other work, handover included: walking long lists 2.7–10×, summing rows of an embedding table 2.4–5.4×. In simulation, a walker that owns its table (GET, PUT and DELETE) wins with writes too: 1.6–2.2× at 4 GHz, 2.4–4.3× with its cache, itself at 0.5 GHz; on the board 12–20× on tables of 34 and 272 MiB, 5.6–8.1× over two cores. Energy not measured yet |

## Layout

| Folder | Contents |
| --- | --- |
| `rtl/` | Verilog-2005: `rtl/cell` the cells and mesh, `rtl/ref` the reference designs (systolic array, RV32I core, bare ALU) and the walker, `rtl/board` the FPGA designs |
| `tb/` | Icarus Verilog testbenches |
| `bench/` | the test programs: sort, hash table and CSV parser for RV32I; the DRAM programs for RV32I and for Linux on the board |
| `sim/` | cell simulator (Rust, no external crates) |
| `tools/` | measurement and test scripts, the Liberty energy counter, the dataflow model |
| `fpga/` | Nexys Video pin constraints; `fpga/rocket` what LiteX, rocket-chip and Buildroot need for the Rocket SoC |
| `docs/` | the story, the report and the stage notes |
| `results/` | outputs of the measurement scripts on the author's machine |

## Licence

Apache License 2.0 ([LICENSE](LICENSE)); third-party notes in [NOTICE](NOTICE).
