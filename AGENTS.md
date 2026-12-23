# Working rules

- **Language:** everything in the repository in English: identifiers, file
  names, comments, program output, documents and commit messages. Address the
  owner in Indonesian.
- **Numbers:** label every number as measured (and how) or assumed (and from
  where). Numbers from memory say so.
- **Order:** answer the question that could kill the concept first (see the
  stages in `README.md`); do not build features ahead of the gate they wait on.
- **Checks run locally**; their results go in the commit message. No CI.
- **Commits:** commit after each finished step. The remote is the public
  repository `nicabreon/chip-exploration`; push only with the owner's word.
- **Licence:** Apache-2.0. Every new source file starts with
  `SPDX-License-Identifier: Apache-2.0` (after the shebang line).
- **`target/` is never committed.** Measurement outputs that back a claim
  are copied to `results/` and listed in `VERIFY.md`.
- **Verilog:** `cell` is a reserved word (Verilog configurations); the cell
  module is `cell_top`.
- **Separate from other projects:** do not copy files from other
  repositories on this machine; write fresh ones here.

## Tools

| Tool | Where |
| --- | --- |
| yosys (yowasp), yosys-abc, iverilog 12 | `~/.local/opt/eda` |
| ASAP7 RVT TT Liberty | `~/.local/share/pdk/asap7` |
| Rust (cargo, clippy, rustfmt) | `~/.cargo/bin`; the simulator has no external crates |
| CACTI 7 (commit `1ffd8df`) | `~/.local/src/cacti`, built with `make`; not in the repository (its licence forbids selling it) |
| Vivado 2026.2 | Windows, `C:\AMDDesignTools\2026.2`; run from WSL by `tools/fpga-cell.sh` (sources are copied to `%TEMP%`, because Vivado on Windows does not read `\\wsl.localhost` paths reliably) |
| LiteX, rocket-chip, Buildroot | `~/litex` (versions and changes in `docs/walker-board.md`, `fpga/rocket/`); not in the repository |
| Nexys Video (XC7A200T-1SBG484C) | connected to the Windows machine (JTAG through Vivado's hardware server, USB-UART on COM3); the owner allows its use for development. `fpga/nexys-video.xdc` holds the pins used, taken from Digilent's `Nexys-Video-Master.xdc` (MIT; downloaded with the owner's permission, kept outside the repository in `~/downloads/digilent-xdc`). Programming writes the FPGA's configuration memory only; do not write the board's flash without the owner's word |

## Commands

| Command | What it does |
| --- | --- |
| `tools/measure-energy.sh` | synthesise the router and the arithmetic units onto ASAP7, simulate the gate-level netlist with random data, and report energy per hop and per operation |
| `tools/measure-sram.sh` | read energy, access time, area and leakage of a cell's local SRAM from CACTI 7 over sizes, read widths, nodes and transistor types |
| `tools/measure-sim.sh` | run the cell simulator over the four workloads and mesh sizes; report hops per operation and the share of energy spent on communication |
| `tools/test-cell.sh` | run the AI layer on the RTL mesh (`rtl/cell`) from 2×2 to 8×8 and check every output, the link crossings and the MAC count against the simulator |
| `tools/measure-cell.sh` | synthesise the cell's router and task engine onto ASAP7 in three clocking variants (none, register-group gates, plus block sleep gate) and report energy per hop, per MAC and per idle cycle |
| `LANES="1 4 8 16" GATINGS=sleep BLOCKS=engine tools/measure-cell.sh` | the same for the vector engine (stage 6: one controller for L MACs) |
| `tools/measure-sys.sh` | the reference weight-stationary systolic array (`rtl/ref/sys_array.v`) on ASAP7 with the same method, for batches 4/16/64 (`docs/comparison.md`) |
| `tools/build-bench.sh` | builds the stage-6 B programs (`bench/`) for RV32I (`riscv64-unknown-elf-gcc`, installed from Ubuntu) and for the host, whose output is the expected checksum |
| `tools/test-rv32.sh` | runs the three programs on the reference RV32I core (`rtl/ref/rv32_core.v`) and checks the checksums |
| `tools/measure-rv32.sh` | the core on ASAP7 per program (slow: VCD of 2-5 GB per run; separate `OUT`s run in parallel) |
| `tools/measure-dfpe.sh` | energy per node firing of the scalar dataflow cell (`rtl/cell/df_pe.v`) |
| `python3 tools/dfmodel.py target/bench/P.bin target/bench/P.dis --hops H` | a program as a dataflow graph: firings, steers, tokens, cycles |
| `python3 tools/compare-b.py` | the stage-6 B table from the three above |
| `tools/measure-breakdown.sh` | energy of the clock-gated RV32I core (sort) and dataflow cell split by part of the circuit (`tools/breakdown.py`, groups in `tools/groups-*.json`): each register group plus the logic that feeds it |
| `tools/measure-alu.sh` | the bare RV32I ALU (`rtl/ref/alu_stage.v`) between registers, random operands: the "compute" share of an instruction (463 fJ on ASAP7) |
| `tools/measure-dram-energy.sh` | energy per operation of systems S0, S0+ and S1: the core, the cache controller (SRAMs as black boxes) and the walker mapped onto ASAP7, each simulated as a netlist inside `tb/tb_rv32_dram.v` (same checksum required) with a VCD window over the measured region; `tools/dram-energy.py` adds SRAM (CACTI) and DRAM (DDR4 currents; HBM2 for comparison) accesses and prints the table. Hours: run it in the background, `JOBS` runs at once |
| `tools/test-dram.sh` | systems S0, S0+ and S1 of `docs/structured-memory.md`: the RV32I core + data cache with MSHRs, prefetch hints and clean (`rtl/ref/dcache.v`) + DRAM model (`tb/dram_model.v`, behind `tb/mem_arb.v`) + the walker beside the controller (`rtl/ref/walker.v`). Checks that sort/hash/parse are unchanged (same cycles as the plain core) and that the DRAM programs (`DPROGS`, default `chase chaselin chaselin-pf embed embed-pf embed-amac hashget hashget-pf hashget-amac hashget-walk`; `-pf` = built with `-DPREFETCH`, `-amac` with `-DPREFETCH -DAMAC`, `-walk` with `-DWALK`) match the host; `T_HIT`/`T_MISS` set the DRAM latency in cycles, `MSHRS` the miss registers, `WCTX` the walker's contexts, `T_NEAR` the cycles its accesses save. About 7 minutes; do not run two at once (they share `target/bench`) |
| `tools/sweep-ghz.sh` | the same systems with DRAM fixed in nanoseconds and the core, cache and walker at 0.5–4 GHz (`GHZ`); hashget against plain, prefetch 2/4/8/16 and AMAC; 8 and 16 MSHRs/contexts (`SIZES`); the walker also with its own cache of 32, 128 and 256 lines (`WCACHES`, `rtl/ref/walker_cache.v`). Builds its own programs in `target/ghz`, so it may run beside `tools/test-dram.sh`. About 35 minutes with progress; `KEEP=1` reruns only what has no right answer yet |
| `tools/test-walker-cache.sh` | the walker's cache (`rtl/ref/walker_cache.v`, off unless `WCACHE` is set in `tb/tb_rv32_dram.v`): hashget three times with every value changed in between (`-DROUNDS=3`) must match the host without a cache and with 32 and 256 lines; two planted faults (lines kept across a handover, a hit without a tag match) must be noticed. About six minutes; run it after any change to the cache |
| `tools/test-kv.sh` | system S2, the walker that owns its table (`rtl/ref/kv_walker.v`, `-DKV` in `tb/tb_rv32_dram.v`): `bench/kvmix.c` with 50% writes through registers and in a batch, without and with a cache, and with the walker at half the clock (`WDIV`, `tb/wk_bridge.v`), must match the host, also with a controller that holds only 4 requests (`MQ`); six planted faults must be noticed. About six minutes; run it after any change to these files or `rtl/ref/walker_cache.v` |
| `tools/test-kv-wait.sh` | the S2 walker alone (`tb/tb_kv_wait.v`), its cache and the clock crossing against a memory that refuses requests at random, compared with a plain key-value model; nine planted faults must be noticed. Under half a minute: run it first after any change to these files; `SEED` and `ROUNDS` for other or longer runs |
| `tools/sweep-kv.sh` | S2 against plain, prefetch, AMAC and S1 over three mixes of GET, PUT and DELETE, with DRAM fixed in nanoseconds; `WGHZ` gives S2 clocks of its own, `MQ` a controller of finite size (`results/sim-kv-wait.txt`). Uses `tools/kv-build.sh`. Hours of CPU time: about 50 minutes for the three runs in `results/sim-kv.txt`, with progress; `KEEP=1` reruns only what has no right answer yet (remove the runs of a walker whose RTL changed) |
| `tools/kv-timing.sh` | an estimate of S2's highest clock on ASAP7 cells, without wires; `pieces` for the hash and the bucket check alone (seconds; the whole walker takes about five minutes) |
| `tools/test-walker-board.py` | simulate the board's walker (`rtl/board/walker_litedram.v`, `walk_batch.v`, `walk_clean.v`) against 8 DRAM banks, an AXI memory and a random cache model, then plant 29 faults and require that each is noticed. About two minutes; run it before every commit that touches these files or `rtl/ref/walker.v` |
| `tools/test-kv-board.py` | simulate S2 for the board (`rtl/board/kv_litedram.v` with `rtl/ref/kv_walker.v`) against models of LiteDRAM's ports and an AXI memory, compared with a plain key-value model, in 17 configurations, then plant 25 faults and require that each is noticed. Half a minute; run it before every commit that touches these files. S2 on the board: `SOC=kv tools/rocket-soc.sh`, `bench/kvstore.c`, `tools/kvstore-table.py` |
| `tools/sweep-kv-board.py` | the speed of the board's S2 with 8, 16 and 32 operations at once, on LiteDRAM's controller and a DDR3 model (`tools/kv-sim-dram.py`, needs `~/litex`; `tb/tb_kv_speed.v`, `bench/kvspeed.c`); `--rfc`, `--rrd` with shorter waits of the DRAM. Every result is checked. A minute and a half |
| `tools/fpga-kv.sh` | size and highest clock of the same in Vivado, out of context; about 6 minutes for each size |
| `tools/sweep-kv-nax.sh` | the same speed with S2 on the DMA port of the generated NaxRiscv and its L2 (`tb/tb_kv_nax.v`); the cores only loop, so what the CPU does with the results is not in it. Two minutes; after `rocket-soc.sh` with `SOC=nax16` |
| `tools/valkey-build.sh` | downloads and builds Valkey 9.2.2 outside the repository, unchanged and with cycle counters (`tools/valkey-instrument.py`), the load generator (`bench/valkeyload.c`) and a sampler that needs no perf (`tools/sample-ip.c`). Then `tools/valkey-sample.py` (trust this one: it does not slow the server), `tools/valkey-share.py`, `tools/valkey-hugepages.sh`. Run them one at a time with the PC idle (`docs/valkey-plan.md`) |
| `tools/duckdb-get.sh` | downloads the official DuckDB 2.0.1 outside the repository, makes the data in `target/duckdb` and builds the sampler. Then `tools/duckdb-sample.py joins\|tpch5\|tpch10 THREADS`, one at a time with the PC idle (`docs/hashjoin-share.md`) |
| `tools/rocket-soc.sh` | LiteX SoC with Rocket (RV64GC), the walker, the LED meter and JTAGBone (`tools/soc_nexys_walker.py`) for the Nexys Video; checks device addresses against `fpga/rocket/rocket.dts`; Vivado, about 14 minutes with progress; staged in `%TEMP%/litex-rocket` only if timing is met and no buffer of the walker is in block RAM (Synth 8-6430: a word read right after its write may be old, which simulation does not show). After a change, run `walkstress` and `cleandiag` on the board: the checksum runs are too short for rare faults (`docs/walker-board.md`) |
| `tools/rocket-linux.sh` | Linux 6.12 (Buildroot, `fpga/rocket/`) with the benchmarks (`tools/build-bench-linux.sh`) in the initramfs, staged beside the bitstream |
| `tools/rocket-soc.sh` with `CPU=naxriscv SOC=nax` | the same SoC with NaxRiscv (out of order; `fpga/rocket/naxriscv.dts`); boot it with `-Images images-nax`. Two cores, an L2 and S2 with 16 operations: `SOC=nax16`, options in `docs/walker-board.md`. Do not name a variable `NAME`: WSL sets it |
| `tools/test-nax-dma.sh` | simulates the generated NaxRiscv with a DMA master (`tb/tb_nax_dma.v`, half a minute): what `walk_clean.v`, `walk_batch.v` and S2 need of its coherent port; `L2=1` for a core with an L2, `SLOTS=8` with `nax-dma8.scala`. `tools/nax-sim-init.py` gives registers and memories the FPGA's start value 0; without it the core stays at X |
| `tools/board-boot.ps1` | on Windows, in the staging folder: program the FPGA, load Linux over JTAG (`board-boot.py`, `jtag-load.py`, `jtag-load.tcl`), run a file of commands, print the results. About 2.5 minutes |
| `tools/board-send.py` | on Windows: send programs to the running Linux over the console (MD5 checked) and run commands |
| `tools/jtagbone.tcl`, `tools/jtag-walker-test.tcl` | the PC as bus master through Vivado; a walker test without the CPU (overwrites DDR3 from 0x9e000000: not while Linux runs) |
| `tools/fpga-fmax.sh` | highest clock of core + data cache + walker (RV32 system) on the Artix-7, out of context |
| `tools/fpga-cell.sh` | Vivado batch run for the Artix-7: one cell placed and routed (utilization, Fmax), and a mesh synthesised for utilization |
| `tools/test-board.sh` | simulate the board design (runner, UART status line, mesh) for 4×4 and 7×7 and check that its runs pass |
| `tools/test-kernel.sh` | simulate the stage-5 board design (`-DKERNEL`: `board_kernel.v` runs the script of `lautan-sim kernel-board`) for 8×8 and check that its runs pass |
| `tools/fpga-board.sh build` / `program` / `read` | bitstream for the Nexys Video; load it over JTAG; read the board's status lines from the USB-UART. `KERNEL=1` builds the stage-5 kernel scenario instead of the AI layer |
| `sim/target/release/lautan-sim kernel-frag` | fragmentation and compaction model of the kernel's space policy (table in `docs/kernel.md`) |
| in `sim/`: `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings`, `cargo test --release` | checks before every commit that touches `sim/`; `tools/test-cell.sh` too before every commit that touches `rtl/cell` or `sim/src/rtl.rs`, and `tools/test-board.sh` before every commit that touches `rtl/board/board_*.v` or `uart_tx.v` |
