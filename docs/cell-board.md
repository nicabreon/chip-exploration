# Stage 4: a mesh of cells on the Nexys Video

## Question

Stage 3 proved cell v0 in RTL simulation. This stage runs it on real hardware: a mesh
of cells in the Artix-7 XC7A200T on the Nexys Video, with the same AI layer, and the
results are checked against the Rust simulator.

## Design

The mesh on the board tests itself, with no software on the PC side other than a UART
reader.

| Part | Contents |
| --- | --- |
| `rtl/board/board_runner.v` | stores the AI layer image from `lautan-sim rtl-layer` in FPGA ROM; each run: reset the mesh, write the configuration, inject the activations per column, check every result against the table of expected ones, count the link crossings and MACs; then repeat forever |
| `rtl/board/board_top.v` | MMCM 100 → 50 or 40 MHz, reset (the CPU RESET button or the centre button), a UART status line every 0.32 seconds, LEDs |
| `rtl/board/uart_tx.v` | UART 115200 baud 8N1 |
| `fpga/nexys-video.xdc` | the pins used, from Digilent's `Nexys-Video-Master.xdc` (MIT) |

One run passes if:

- every result equals that of the simulator;
- there are no other results;
- the numbers of results, link crossings, and MACs equal the simulator's counts.

The status line (hexadecimal) holds the number of runs, failed runs, errors, cycles,
results, link crossings, and MACs of the last run, side by side with the simulator's
figures (`xout`, `xlnk`, `xmac`).

| LED | Meaning |
| --- | --- |
| 0 | heartbeat (blinking) |
| 1 | all runs passed |
| 2 | there is a failed run |
| 3 | a run is in progress |
| 7..4 | bits 19..16 of the number of runs |

Loading the bitstream only fills the configuration memory of the FPGA. Its contents are
lost when the board is switched off, and the board's flash is not touched.

## Simulation first (measured)

`tools/test-board.sh` runs the same board design in iverilog, including the UART, and
reads its status line. 4×4 and 7×7 pass, with the same cycle, crossing, and MAC figures
as the mesh test of stage 3.

## Results on the board (measured)

AI layer with a 4×16 weight block per cell, batch 4, seed 21.

| | 4×4 mesh | 7×7 mesh |
| --- | --- | --- |
| Clock | 50 MHz | 40 MHz |
| Setup / hold slack | +0.660 / +0.032 ns | +0.087 / +0.010 ns |
| LUT | 31,500 (23.5%) | 103,987 (77.7%) |
| Flip-flops | 29,206 | 87,953 |
| BRAM36 | 64 | 202 (196 for the cell SRAMs, the rest for the image) |
| Slices occupied | 34.8% | 97.0% |
| Vivado build time | 16 minutes | 31 minutes |
| Cycles per run (first injection → last result) | 346 (same as the RTL simulation) | 373 (same as the RTL simulation) |
| Results per run | 64 correct out of 64 | 112 correct out of 112 |
| Link crossings per run (= simulator) | 384 | 1,344 |
| MACs per run (= simulator) | 4,096 | 12,544 |
| Runs per second (including writing the configuration) | ≈ 51,700 | ≈ 17,500 |
| Runs observed, failed | 240,689, 0 | 2,722,397, 0 (≈ 34 billion MACs, 305 million results checked) |

The cycle, result, crossing, and MAC figures on the board are exactly the same as in
simulation. So the chain Rust simulator → RTL → FPGA is consistent down to every link
crossing.

Most of the time of one run is spent writing the configuration: 1,904 words for 7×7,
one word per cycle over one bus. The AI layer itself finishes in 373 cycles.

## What it means

1. **Cell v0 works in hardware.** This is no longer a model. 49 cells, each with its
   own router, task engine, and SRAM, run the AI layer without a single error in
   2.7 million repetitions.
2. **The Artix-7 200T is full at 49 cells.** The slices are 97% occupied. For more
   cells on this board:
   - move the MACs to DSPs (740 DSPs are still idle);
   - move the configuration tables to LUTRAM;
   - cut the critical path (a token straight from the router arbiter to the
     accumulator, `docs/cell-rtl.md`) with a token register at the engine input.
3. **Configuration over one bus is slow.** On a real chip, the configuration and the
   weights had better flow through the mesh too (configuration packets), not over a
   global bus. This is also part of the job of the space-arranging kernel (stage 5).

## Limits

- One kind of work (the AI layer) with one image per size. Another image needs a
  rebuild (16–32 minutes), because the image is stored in FPGA ROM.
- Energy on the FPGA is not measured. An FPGA does not represent the energy of a chip,
  and `cell_cg` on the FPGA is only a wire.
- The 7×7 slack at 40 MHz is thin (+0.08 ns); 50 MHz was not tried for 7×7.

## How to repeat it

| Command | Result |
| --- | --- |
| `tools/test-board.sh` | simulation of the board design, 4×4 and 7×7 |
| `P=4 tools/fpga-board.sh build` then `program` then `read` | build, load, read the 4×4 status line (`P=7` for 7×7) |

Reading the UART uses PowerShell on Windows (`System.IO.Ports.SerialPort`, COM3),
called from WSL.
