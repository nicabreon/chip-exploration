# Verifying the numbers

Every number in [docs/report.md](docs/report.md) that is marked as measured
comes from a script in `tools/`. This file lists, for each claim, the
command, what it checks along the way, and the value it gave on the
author's machine. The raw outputs are in [results/](results/). Scripts write
into `target/`, which is not committed.

Expect small differences: ABC's technology mapping is not bit-exact across
builds, and the author saw about ±10–15% between runs that changed
unrelated logic. Ratios between designs are more stable than absolute
numbers. Functional results (checksums, cycle counts, MAC counts) must
match exactly.

## Tools

The measurements ran on Ubuntu 24.04 (WSL2), 16 cores, 7 GB RAM.

| Tool | Version used | Needed for |
| --- | --- | --- |
| Yosys (with `yosys-abc`) | 0.71 (YoWASP build) | every energy measurement |
| Icarus Verilog | 12.0 (Ubuntu package `iverilog`) | every simulation |
| Python | 3.12, standard library only | `tools/liberty.py`, `tools/dfmodel.py`, `tools/compare-b.py` |
| RISC-V GCC | 13.2 (Ubuntu package `gcc-riscv64-unknown-elf`) | the three test programs |
| Host GCC | any | expected checksums of the test programs |
| Rust | stable (1.100 used), no external crates | the cell simulator, `tools/test-cell.sh` |
| CACTI 7 | HewlettPackard/cacti, commit `1ffd8df` | SRAM energy only (`tools/measure-sram.sh`) |
| Vivado | 2026.2 | FPGA stages only (not needed for the report) |

The scripts call `yosys`, `yosys-abc`, `iverilog`, `vvp` and
`riscv64-unknown-elf-gcc` from `PATH`.

**ASAP7 cell library.** Not included here; it is distributed by the ASAP7
authors under its own licence. The scripts read the RVT, typical-corner NLDM
Liberty files from `$PDK_DIR/asap7` (default `~/.local/share/pdk/asap7`).
The files used, from `flow/platforms/asap7/lib/NLDM` of
[OpenROAD-flow-scripts](https://github.com/The-OpenROAD-Project/OpenROAD-flow-scripts),
uncompressed:

```
asap7sc7p5t_AO_RVT_TT_nldm_211120.lib
asap7sc7p5t_INVBUF_RVT_TT_nldm_220122.lib
asap7sc7p5t_OA_RVT_TT_nldm_211120.lib
asap7sc7p5t_SEQ_RVT_TT_nldm_220123.lib
asap7sc7p5t_SIMPLE_RVT_TT_nldm_211120.lib
```

## Functional checks first

These run in seconds to minutes and must all pass before any energy number
means anything.

| Command | Passes when |
| --- | --- |
| `cd sim && cargo test --release` | all tests pass |
| `tools/test-cell.sh` | the RTL mesh (2×2 to 8×8) gives the simulator's outputs, link crossings and MAC counts |
| `tools/build-bench.sh` | builds `target/bench/{sort,hash,parse}` for RV32I and the host; expected checksums `2ea0deea`, `d909ba74`, `33bbb7d0` |
| `tools/test-rv32.sh` | the RV32I core gives those checksums; cycles/instructions: sort 85093/66355, hash 54843/44630, parse 208708/165960 |
| `tools/test-walker-board.py` | the board's walker (registers, batches, DRAM bridge) gives every value, the table handover (`walk_clean.v`) leaves nothing stale in a random cache model, and the testbenches notice each of 29 planted faults |

## Claims and the commands behind them

Energies are per operation at 1 GHz and include clock-pin and register
energy. "Gated" means Yosys `clockgate` inserted ASAP7 ICG cells.

| Claim in the report | Command | Value here | Raw output |
| --- | --- | --- | --- |
| Bare INT8 MAC 221 fJ; 32-bit add 256 fJ | `tools/measure-energy.sh` | mac8 220.9 fJ, add32 255.9 fJ | `results/energy.txt` |
| One 100 µm hop 135–140 fJ | `tools/measure-cell.sh` (router part); the stage-1 router is in `tools/measure-energy.sh` | see `docs/cell-rtl.md` and `docs/kernel.md` | `results/energy.txt` (router5) |
| Vector cell 875 / 444 / 370 / 323 fJ per MAC for L = 1 / 4 / 8 / 16 | `LANES="1 4 8 16" GATINGS=sleep BLOCKS=engine tools/measure-cell.sh` | engine fJ per cycle × cycles / 3072 MACs, plus 34 fJ SRAM per MAC | `results/cell-energy.txt` |
| Systolic array 463 / 303 / 259 fJ per MAC at batch 4 / 16 / 64 | `tools/measure-sys.sh` | gated rows, plus SRAM as the script prints | `results/sys-energy.txt` |
| ALU with registers ≤ 463 fJ, 104 µm² | `tools/measure-alu.sh` | 463 fJ; RTL and netlist checksum `62dd6e26` | `results/alu-stage.txt` |
| RV32I core 1.77–1.83 pJ logic per instruction, 784 µm² (gated) | `tools/measure-rv32.sh` (slow: a 2–5 GB VCD per program; set separate `OUT=` to run programs in parallel) | gated fJ per cycle × cycles / instructions | `results/rv32-energy.txt` |
| Dataflow cell 3,544 fJ per firing, 1,842 µm² | `tools/measure-dfpe.sh` | gated 2210.16 fJ per cycle × 6414 cycles / 4000 firings | `results/df-pe.txt` |
| Dataflow graphs: firings, STEERs, tokens; cells 2.8–3.7× the core's energy | `python3 tools/compare-b.py` (needs the two lines above and `tools/build-bench.sh`) | table with 1 and 2 hops a token | `results/compare-b.txt` |
| Energy by part: register-file read muxes 36% of an RV32I instruction (sort); choosing the task entry and operands 42% of a dataflow firing | `tools/measure-breakdown.sh` (about 10 minutes; netlists as above but with register names kept) | RV32I 1492.6 fJ per cycle, of which register-file read 645.8; dataflow cell 2158.3 fJ per cycle, of which task entry 502.6 and operands 400.8 | `results/breakdown-rv32-sort.txt`, `results/breakdown-dfpe.txt` |
| Conventional systems with DRAM (timing only, no energy yet): S0 waits 89% / 48% / 79% of the time in chase / embed / hashget; prefetch hints (S0+) make embed 1.73× and hashget 1.31× faster (AMAC: hashget 1.63× at 3× the instructions, embed 1.55×), chase not at all; chase laid out again in software walks 5.3× faster (4.8% waiting) but the relayout costs 122.5 cycles a node, break-even at about 1.35 walks. S1, the walker beside the DRAM controller: hashget 55.4 cycles a GET with 8 contexts (2.9× faster than AMAC, 31 instructions a GET instead of 125) and 43.2 with 16 (`WCTX=16`), but 4.26 DRAM line reads a GET instead of 2.2–2.4 | `tools/test-dram.sh` (about 6 minutes; the programs run in parallel) | region lines: cycles, holds, DRAM reads per program | `results/dram-s0.txt` |
| The same simulation at 0.5–4 GHz with DRAM fixed in nanoseconds: the walker's lead over the best of plain, prefetch 2/4/8/16 and AMAC is 3.38× / 2.88× / 1.46× / 1.14× / 1.10× with 8 MSHRs and 8 contexts, 3.38× / 3.70× / 1.96× / 1.55× / 1.24× with 16 of each; the walker stays at 54 ns a GET with 8 contexts, 39–41 ns with 16 from 2 GHz | `tools/sweep-ghz.sh` (about 35 minutes, 105 simulations in parallel; `KEEP=1` reuses finished runs) | 105 checksums `e4a2bc35`; 1 GHz with 8 gives the cycles of `results/dram-s0.txt` | `results/sim-ghz.txt` |
| The walker with a small cache of its own (`rtl/ref/walker_cache.v`), same sweep: with 256 lines (16 KiB) the DRAM reads fall from 4.26 to 2.23 a GET and the lead at 4 GHz rises from 1.10× to 1.96× (8 contexts) and from 1.24× to 2.26× (16); with 32 lines (2 KiB) 3.36 reads, 1.36× and 1.56×. The cache is dropped at every table handover: hashget three times with every value changed in between matches the host, and two planted faults (old lines kept, a hit without a tag match) are noticed | `tools/sweep-ghz.sh` as above; `tools/test-walker-cache.sh` (about six minutes) | `walkc32/128/256` columns, `wcache` lines; `test-walker-cache: PASS` | `results/sim-ghz.txt` |
| A walker that owns its table and does GET, PUT and DELETE (system S2, `rtl/ref/kv_walker.v`), simulated beside a 4 GHz core with the walker at 0.5 GHz, 16 MSHRs and contexts, over the best of plain, prefetch and AMAC: 1.62× / 1.98× / 2.23× with 0 / 10 / 50% writes, 2.39× / 2.97× / 4.30× with a 256-line cache; S1 there 1.67× / 0.90× / 0.54×. Making a batch's list is not counted | `GHZ=4 SIZES=16 WGHZ="= 2 1 0.5 0.25" tools/sweep-kv.sh`, `GHZ=4 SIZES=8 WGHZ="= 0.5" tools/sweep-kv.sh`, `GHZ=1 WGHZ="= 0.5" tools/sweep-kv.sh`; `tools/test-kv.sh` | checksums `6eea79ab`, `0766a563`, `3eae51e4` (three mixes) in all 198 simulations; `test-kv: PASS` | `results/sim-kv.txt` |
| S2 with a DRAM controller that refuses it when full: with room for as many requests as the walker has contexts (16), the same system keeps 2.38× / 2.96× / 4.29× with 0 / 10 / 50% writes and a 256-line cache; with room for 8, 2.13× / 2.68× / 3.88×. The software is never refused | `KEEP=1 GHZ=4 WGHZ=0.5 SIZES=16 WALKS="kv kvb" MQ=16 tools/sweep-kv.sh` (and `MQ=8`; `GHZ=1` with 0, 4, 8, 16, 32); `tools/test-kv-wait.sh` | the same three checksums in all 84 S2 simulations; `test-kv-wait: PASS` | `results/sim-kv-wait.txt` |
| That walker's RTL reaches 0.7–0.8 GHz on ASAP7 cells without wires, with 8 or 16 DRAM requests queued (the simulated one queues 64); its hash 1.3 GHz in one cycle, 3.0 GHz in three | `tools/kv-timing.sh`, `tools/kv-timing.sh pieces` (Yosys 0.33 used here; an estimate, no layout) | slowest path 1,277 and 1,417 ps, flip-flop included | `results/kv-timing.txt` |
| On the board (Rocket RV64GC at 50 MHz, DDR3, Linux): handing a new table over to the walker and doing 2,048 hash-table GETs in one batch takes 1.76 ms (mean of 20 runs, 1.32–2.94; the GETs alone 1.25), 8.89 ms with the best software (prefetch, huge page; mean of 20 runs): 5.0×. 154.9 million GETs without a wrong answer, 1,600 handovers without a stale value. An earlier bitstream answered about one GET in 1.4 million wrongly (`docs/walker-board.md`). `walker_litedram` takes 4,040 of 43,424 LUTs | needs the Nexys Video and Vivado: `tools/rocket-soc.sh`, `tools/rocket-linux.sh`, `tools/board-boot.ps1`, `tools/board-send.py` (`docs/walker-board.md`) | checksum `e4a2bc35` in every run; ns per program | `results/board-rocket.txt` |
| Beside an out-of-order core (NaxRiscv RV64GC, same board, kernel and programs) the walker's gain over the best software on the same core is about the same: 7.75 ms against 1.44 ms, 5.4× (95% interval 4.9–6.0), with its default data cache; 7.71 against 1.36, 5.7× (5.2–6.3), with 8 misses at once; Rocket measured the same way 8.79 against 1.61, 5.5× (4.8–6.3). Software: prefetch distance tuned on each, 15 runs; walker: 20 runs, handover included. 149.7 million GETs without a wrong answer, 880 handovers without a stale value | `CPU=naxriscv SOC=nax tools/rocket-soc.sh`, `SOC=nax tools/test-nax-dma.sh`, then as above with `-Images images-nax` | checksum `e4a2bc35` in every run | `results/board-nax.txt` |
| Tables far larger than any cache, 32–272 MiB, 2^20 operations a batch, beside Rocket and NaxRiscv, best of eight or nine software methods: GETs 12.2–17.8× without and 1.8–12.3× with one handover of the table, embedding rows 5.7–8.4× and 1.0–5.3×. The walker takes the same time at 32 and 256 MiB; handing over 256–272 MiB takes 1.4–1.8 s | on the board `sweepbig 2` (`PROGS=sweepbig tools/build-bench-linux.sh`, 190 huge pages), then `tools/sweep-table.py -e target/bench-linux/sweepbig.expect results/board-big.txt`; the software alone on a PC: `target/bench-linux/sweepbig.pc 5` | all 16 checksums equal to the host's, 0 wrong | `results/board-big.txt`, `results/pc-big.txt` |
| The walker that owns its table (S2) on the board, tables of 34 and 272 MiB, batches of 2^18 operations, 0 / 10 / 50% writes, over the best of plain, prefetch and AMAC: 12.3–19.6× beside Rocket, 11.6–15.3× beside NaxRiscv; loading the table by PUTs 10.1–13.1× and 8.2–8.8×. No handover when the table changes. Freed nodes beyond 1,024 are lost. `kv_litedram` takes 13,456 of 57,280 LUTs | `tools/test-kv-board.py`; `SOC=kv tools/rocket-soc.sh` (and `CPU=naxriscv SOC=naxkv`); on the board `kvstore -h 2` (`PROGS=kvstore tools/build-bench-linux.sh`, 190 huge pages) and `kvstore -s 15 20`, then `tools/kvstore-table.py -e target/bench-linux/kvstore.expect results/board-kv.txt` | `test-kv-board: PASS`; all 24 checksums equal to the host's, 0 wrong; about 72 million operations more on each core without a wrong checksum | `results/board-kv.txt` |
| S2 against two NaxRiscv cores with a shared 512 KiB L2, 34 and 272 MiB, 0 / 10 / 50% writes: 5.4–6.8× over the best software on both cores together, 10.6–13.7× over one of them; `kv_litedram` takes 14,245 LUTs, one core 26,100 | bitstream and images as in `docs/walker-board.md`; on the board `kvstore -t 2 -d 8192` and `kvstore -t 1 -d 8192`, then `tools/kvstore-table.py -e target/bench-linux/kvstore.expect results/board-kv2.txt` | all 24 checksums equal to the host's, 0 wrong | `results/board-kv2.txt` |
| S2 with more operations at once, simulated on LiteDRAM's controller and a DDR3 model: 8 operations within 5% of the board; 16 are 1.19–1.35× as fast, 32 are 1.21–1.40×; a refresh wait of 260 ns in place of 1,040 gives 11–12% more. 11,247 / 12,894 / 15,276 LUTs and at most 71 / 72 / 56 MHz by itself | `tools/sweep-kv-board.py`, `--rfc`, `--rfc --rrd`; `tools/fpga-kv.sh`; `tools/test-kv-board.py` | `sweep-kv-board: PASS`, no wrong result; `test-kv-board: PASS` | `results/sim-kv-board.txt` |
| S2 with 16 operations at once on the board, with a refresh wait of 260 ns, against the same two NaxRiscv cores: 1.11–1.33× as fast as with 8 and the long wait, 5.6–8.1× over the best software on both cores together, 10.9–16.5× over one (34 and 272 MiB); `kv_litedram` takes 14,252 LUTs | bitstream as in `docs/walker-board.md`; `kvstore -t 2 -d 8192 2 20`, the same with `-t 1` and 23, `-t 1 -d 8192 2 18`, `-t 2 -d 8192 -s 15 20`, then `tools/kvstore-table.py -e target/bench-linux/kvstore.expect results/board-kv3.txt`; `tools/test-kv-board.py`, `tools/sweep-kv-nax.sh`, `L2=1 SLOTS=8 bash tools/test-nax-dma.sh` | all 36 checksums equal to the host's, 0 wrong; all tests PASS | `results/board-kv3.txt` |
| Four lines of S2's results on their way at once, not one: S2 alone is faster (53 ms in place of 56 for 2^18 GETs), but the CPU that reads them falls behind and the whole is 13–17% slower with two cores; dropped | the same commands | all 36 checksums equal to the host's | `results/board-kv3-four-writes.txt` |
| Where an unchanged Valkey 9.2.2 spends its time with UUID keys, JSON values and counters: hash and table, S2's part, 7–19%; with the entry 17–40%; huge pages alone 13% more commands a second | `tools/valkey-build.sh` (downloads Valkey), `tools/valkey-sample.py`, `tools/valkey-share.py` with `tools/valkey-table.py`, `tools/valkey-hugepages.sh`; five minutes in all, on a PC with nothing else running | every answer of the server checked; two methods, within 4 points of each other but for the limiter with four I/O threads (6 and 7); not the board | `results/valkey-share.txt` |
| Where an unchanged DuckDB 2.0.1 spends its time: S2's sure part 44–64% in pure joins, 12–16% in the 22 TPC-H queries (limit 1.13–1.19×) | `tools/duckdb-get.sh` (downloads DuckDB), `tools/duckdb-sample.py`; about a minute for each setting, on a PC with nothing else running | the official program, sampled; the join's share next to DuckDB's own profiler, which counts some parts differently; one-thread runs made twice; not the board | `results/hashjoin-share.txt` |
| Handing a table over to S1 by reading 16 KiB or more of other memory, so that the CPU's 16 KiB cache writes everything back: 0.2–0.6 ms for 16–64 KiB, whatever the table's size, in place of 1.85 s for 272 MiB; NaxRiscv only | on the board `kvstore -c 3 18` | 0 old values of 12,800 from 16 KiB on; 7,018 without a handover | `results/board-kv.txt` |
| The same work with a better way for the core to read the walker's answers (no change to the RTL), handover included: hash GETs 3.0–11.2×, 7.2–8.1× for the 544 KiB table; embedding rows 2.4–5.4× (3.2–8.6× without the handover); lists 2.7–3.4× with one or two at once, 8.2–10.0× from 8 on. Where the time of a short batch goes: beside Rocket the core takes 0.27 us to read and add up an embedding answer, the walker 0.22 us to find it | on the board `/root/bench/sweep 12 ef`, `sweep 12 lm`, `sweep 12`, `walkfloor 40`; `tools/sweep-table.py -e target/bench-linux/sweep.expect results/board-sweep-read.txt` | 130 checksums equal to the host's, 0 wrong | `results/board-sweep-read.txt`, `results/board-floor.txt` |
| Other work on the board, beside Rocket and NaxRiscv, handover included, best of five software methods: 65,536 or 16,384 nodes in lists 2.7–3.3× with one or two lists at once, 5.0–5.7× with four, 7.8–10.1× with 8 to 1,024; sums of 64-byte embedding rows, tables of 16 KiB to 8 MiB, 1.6–4.5× (2.1–6.5× without the handover). Hash GETs again with a leaner interleaved software: 1.9–11.3× with 2,048 GETs | on the board `/root/bench/sweep 12 ef`, `sweep 12 lm`, `sweep 12`, then `tools/sweep-table.py -e target/bench-linux/sweep.expect results/board-sweep-more.txt`; `cleandiag 700 hp`, `walkstress 10` | 130 checksums equal to the host's; 0 stale in 2,800 handovers, 0 wrong of 171.7 M GETs | `results/board-sweep-more.txt` |
| Where the walker wins and loses on the board, `walk_clean.v` watching 16 MiB: 33 points beside Rocket and NaxRiscv, handover included, best of five software methods at each point: 2.0–12.8× with 2,048 GETs on tables from 4 KiB to 8.5 MiB and chains of 1.4 to 29 nodes, of which 4.6–7.2× for tables of 4.3 and 8.5 MiB; 0.46–0.61× with 64 GETs per table change, 1.3–1.4× with 128. Repeats of a point differ by up to 19% | on the board `/root/bench/sweep 12` (`tools/build-bench-linux.sh`), then `tools/sweep-table.py -e target/bench-linux/sweep.expect results/board-sweep-16m.txt`; then `cleandiag 700 hp`, `walkstress 10` | all 84 checksums equal to the host's; 0 stale in 2,800 handovers, 0 wrong of 171.6 M GETs | `results/board-sweep-16m.txt` |
| The same with the first `walk_clean.v`, which watched 2 MiB only, 33 points on each of three core configurations, handover included, best of five software methods at each point: 2.0–12.5× with 2,048 GETs on tables from 4 KiB to 2.1 MiB and chains of 1.4 to 29 nodes; 0.75–0.87× with 128 GETs per table change, 1.6–1.8× with 256; 0.14–0.55× for freshly built tables of 4.3 and 8.5 MiB (the GETs alone 6.4–12.4×). Repeats of a point differ by up to 9% | on the board `/root/bench/sweep 12` (`tools/build-bench-linux.sh`), then `tools/sweep-table.py -e target/bench-linux/sweep.expect` | 99 checksums equal to the host's | `results/board-sweep.txt` |
| SRAM 230 fJ per 32-bit read, 540 fJ per 128-bit read | `tools/measure-sram.sh` (needs CACTI) | 22 nm CACTI scaled to 7 nm, see `docs/sram-energy.md` | `results/sram.txt` |

The energy ledger in the report splits the sort program's numbers as
follows. RV32I: compute = the ALU measurement (463 fJ); data memory = loads
and stores × 230 fJ / instructions; deciding = the rest of the core's logic
energy plus instruction fetch (230 fJ per instruction-memory read; 85,093
reads for 66,355 instructions in sort, because a stalled fetch is read
again). Dataflow
cell: compute as for the core; network = tokens × 140 fJ / instructions;
deciding = firings × 3,544 fJ / instructions minus compute. The model counts
come from `tools/dfmodel.py`, whose rules (one STEER per open branch region
a value crosses, copy nodes for fan-out above 2, constants folded, memory in
program order through one port) are in its header comment.

## What is not checked by these scripts

- The CPU and GPU figures from other authors (Dally, Keckler, Hameed et al.,
  Pedram et al.): follow the links in the report.
- The FPGA results of stages 4 and 5 need the Nexys Video board and Vivado
  (`tools/fpga-board.sh`, `tools/test-board.sh`, `tools/test-kernel.sh`), and
  so do those of the walker beside Rocket (`docs/walker-board.md`).
