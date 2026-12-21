# Stage 3: RTL of one cell (cell v0)

## The question

Stages 1 and 2 used separate pieces: the stage 1 router without flow control, an
INT8 MAC without a controller, and a simulator that assumes each cell works
perfectly at one operation per cycle. This stage answers three things:

1. Can a real cell (router, task engine, SRAM) run an AI layer with the same
   results and the same traffic as the simulator?
2. How much energy does that cell take per hop, per MAC and per idle cycle, when
   its controller is counted too?
3. Does it fit in the Artix-7 on the Nexys Video, and at what frequency?

## The design of cell v0

Everything is in `rtl/cell/`, Verilog-2005.

| Part | Contents |
| --- | --- |
| Flit (47 bits) | 32 bits of data, a 4-bit destination task number, 5-bit destination x and y, a column multicast flag |
| `cell_router.v` | five directions (local, east, west, south, north); an input queue of two flits per direction as the only register per hop; XY routing; a round-robin arbiter per output; valid/ready. Column multicast: in the destination column, each cell that is passed gets a local copy, then the flit is forwarded to the destination y |
| `cell_engine.v` | 16 tasks, not instructions. An arriving token names its task. MACV: one token holds 4 INT8 values and triggers `lanes × n` MACs with a stream of weights from the SRAM. ADDV: adds the token to an accumulator. SEND: after enough signals, sends `n` accumulators to another cell or to the host. 16 accumulators of 32 bits; one operation per cycle |
| SRAM (`cell_sram` in `cell_top.v`) | 16 KiB, 1,024 rows × 128 bits; one row is read per 16 MACs, and the next row is requested when the last byte is used, so the weight stream stops only when it jumps |
| `cell_top.v`, `cell_mesh.v` | one cell, and a W × H mesh. The host injects tokens through the north port of the top row |
| `cell_cg.v` | block clock gate: the router and the engine sleep (without a clock) when there is no work |

The mapping of the AI layer is the same as in the simulator: the weights stay in the
cells, the activations are spread down along the columns (multicast), the partial
sums move west one hop per cell, and column 0 sends the results to the host.
`lautan-sim rtl-layer` makes the task configuration, the SRAM contents, the tokens and
the expected results for the RTL mesh (`sim/src/rtl.rs`).

Two problems were found during testing and fixed in the design:

- **Deadlock.** At first, tokens from the host entered through the local queue that
  SEND also uses. An engine in the middle of a SEND waited for that queue to empty,
  while the head of the queue waited for the engine. Now the host enters through the
  north port of the top row, and the chain of waiting has no cycle: MAC and ADDV
  never wait for the network, SEND waits only for the cell to its west, and column 0
  sends to the host, which is always ready.
- **One cycle late reading the SRAM.** The read request was at first registered
  twice (in the engine and in the SRAM), so the first MAC used old data. Now the read
  request is combinational.

## Functional test against the simulator (measured)

`tools/test-cell.sh`: iverilog runs the RTL mesh. Every result must be the same as
the Rust simulator's. The number of link traversals and the number of MACs must also
be the same.

| Mesh | Weight block per cell | Batch | Results | Link traversals (RTL = simulator) | MACs | RTL cycles | Simulator cycles |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 2×2 | 2×8 | 4 | 16 correct | 32 | 256 | 98 | 73 |
| 4×4 | 2×8 | 2 | 16 correct | 96 | 512 | 67 | 43 |
| 4×4 | 4×16 | 4 | 64 correct | 384 | 4,096 | 347 | 279 |
| 6×6 | 4×8 | 4 | 96 correct | 720 | 4,608 | 248 | 157 |
| 8×8 | 4×16 | 4 | 128 correct | 1,792 | 16,384 | 383 | 291 |

The traffic is exactly the same, so the communication figures of stage 2 hold for a
real cell. The RTL is 1.2–1.6× slower than the simulator. The suspected causes (not
yet measured one by one):

- each token needs one dispatch cycle;
- the local multicast copy and its forwarding happen one after the other, not
  branching in one cycle;
- SEND sends one accumulator per cycle;
- the weight stream stops for one cycle when the task changes.

## Energy in ASAP7 (measured)

`tools/measure-cell.sh`, the method of stage 1:

- yosys maps to ASAP7 RVT TT, with DFFHQNx1 flip-flops;
- iverilog runs the netlist, which must give the same checksum as the RTL in every
  mode;
- `tools/liberty.py` computes the energy from the toggles;
- 1 GHz, 0.7 V.

Three clock variants:

- **plain**: without clock gating;
- **gated**: yosys `clockgate` puts each group of ≥ 4 registers with the same enable
  behind one ICGx1;
- **sleep**: the gated variant, plus one ICGx1 per block that turns off the whole
  clock of the router or the engine when idle.

`liberty.py` now models the ASAP7 ICG cell (`latch_posedge_precontrol`). The energy of
the ICGs is counted as clock energy.

### Router (the cell in the middle of a 3×3 mesh)

| Mode | Plain | Gated | Sleep |
| --- | --- | --- | --- |
| One west→east flow, one flit per cycle | 761 fJ/hop | 183 fJ/hop | 184 fJ/hop |
| Five flows at once (full load) | 204 fJ/hop | 134 fJ/hop | 135 fJ/hop |
| One flow, 25% of cycles carry a flit | 2,865 fJ/hop | 524 fJ/hop | 412 fJ/hop |
| Idle | 694 fJ/cycle | 59 fJ/cycle | **2.0 fJ/cycle** |

- 500 flip-flops; cell area 294–341 µm² (Liberty area, without wires).
- Full load without gating (204 fJ) is almost the same as the router5 of stage 1
  (205 fJ). That is a cross-check of the method.
- The wires to the neighbours are not included: 0.88 fJ/µm per hop (stage 1, wire
  capacitance is an assumption).

### Task engine (without SRAM)

MACV with 16 accumulators and 4 lanes (64 MACs per token), 48 tokens = 3,072 MACs in
3,187 cycles.

| Variant | Per MAC (logic + clock) | SRAM read per MAC | Idle |
| --- | --- | --- | --- |
| Plain | 3,590 fJ | 34 fJ | 3,027 fJ/cycle |
| Gated | 877 fJ | 34 fJ | 332 fJ/cycle |
| Sleep | 878 fJ | 34 fJ | **2.7 fJ/cycle** |

- Details of the engine:
  - 2,181 flip-flops, 1,024 of them the configuration table;
  - 103 ICGs in the sleep variant;
  - cell area 1,164–1,324 µm².
- The SRAM read uses CACTI 22 nm for 128 bits (1,542 fJ, measured), times the 7 nm
  scale of 0.35 (an assumption of stage 2b). The result is 540 fJ per read, one read
  per 16 MACs.
- In MACV, half of the energy per cycle is the clock (405 of 846 fJ). The rest is the
  multiplier, the adder, the muxes that select the accumulator and the weight byte,
  and the counters.

## What it means

1. **Communication stays cheap.** A real cell moves a flit at 135–184 fJ per hop when
   traffic is dense. That is cheaper than the 205 fJ used by stage 2, and the traffic
   is exactly the same as the simulator's. The conclusion of stage 2 for AI does not
   change.

2. **A programmable MAC is 4× more expensive than a bare MAC.** Engine v0 spends
   878 fJ per MAC, while the bare INT8 MAC of stage 1 spends 221 fJ.
   - The budget per MAC for an AI layer with 16 KiB blocks:
     - engine 878 fJ;
     - SRAM 34 fJ;
     - communication ≈ 3 fJ (hops per MAC from stage 2b, times 184 fJ + 100 µm of
       wire at 88 fJ).
   - The total is ≈ 915 fJ per MAC, 3.5× the estimate of stage 2b (258 fJ).
   - The split is now 96% engine, 4% SRAM, 0.3% communication.
   - What wastes the energy is control and the clock per operation, not the network.

3. **Without a block clock gate, an idle cell uses as much power as a working cell.**
   - With gating per group of registers only, an idle cell still takes 391 fJ/cycle
     (router 59 + engine 332). That is 0.39 mW per cell, or ≈ 390 W per million idle
     cells at 1 GHz.
   - With the block clock gate, the figure is 4.7 fJ/cycle. That is on a par with the
     leakage of the cell's own logic, and below the leakage of a 16 KiB SRAM at 300 K
     (20–48 fJ/cycle, stage 2b).
   - So a sleep gate per block is mandatory. After that, the cost of an idle cell is
     set by the leakage of the SRAM, not by the logic.

4. **Sparse traffic makes a hop more expensive.** At 25% load, one hop is 412 fJ, not
   184 fJ. The AND-OR crossbar returns to zero when there is no flit, so each lone
   flit charges and discharges the whole bus. Holding the last value at the output
   probably cuts this (not yet measured).

## FPGA: Artix-7 XC7A200T on the Nexys Video (measured)

`tools/fpga-cell.sh`, Vivado 2026.2, out-of-context, XC7A200T-1SBG484C. In the FPGA,
`cell_cg` becomes a plain wire; the clock saving applies only to a chip.

| Design | LUT | Flip-flop | BRAM36 | DSP | Notes |
| --- | --- | --- | --- | --- | --- |
| One cell (place and route) | 2,383 (router 1,034, engine 1,276) | 1,976 | 4 | 0 | Fmax 66.6 MHz |
| 4×4 mesh (synthesis only) | 32,054 | 30,012 | 64 | 0 | ≈ 2,000 LUTs per cell |
| Capacity of the XC7A200T | 134,600 | 269,200 | 365 | 740 | |

- **The limit is the LUTs.** ≈ 67 cells fit by LUTs, 91 cells by BRAM. A 7×7 mesh
  (49 cells, ≈ 73% of the LUTs) is realistic for stage 4. 8×8 (≈ 95%) is too tight to
  route.
- **Fmax 66.6 MHz** (period 10 ns, slack −5.0 ns).
  - The critical path: head of the router queue → route → arbiter → the engine
    accepts an ADDV token in the same cycle → read of the task configuration → 32-bit
    accumulator adder.
  - 20 logic levels, 73% wire delay.
  - A token register at the input of the engine will cut this path in two.
- The INT8 multiplier is mapped to LUTs, not to a DSP. There are 740 idle DSPs, so
  moving the MAC to a DSP will free LUTs for more cells.

## Limits

- Energy without glitches (simulation without delays), without the clock tree, and
  without wires inside the block other than 0.2 fF per sink. The same as stage 1.
- The functional test covers meshes of at most 8×8 and one kind of work (the AI
  layer). FFT, reduce and axpy are not yet mapped to the tasks of the cell.
- Engine v0 does not yet check permissions (the permission checker in the concept
  document) and cannot yet be reconfigured without a reset.
- The SRAM is not synthesised for ASAP7. Its energy comes from CACTI 22 nm with an
  assumed scale, and its leakage is not yet included in the idle figures above.
- 1 GHz in ASAP7 is an assumption. The timing of the ASAP7 netlist has not yet been
  checked (there is no STA tool here yet). The dynamic energy per operation does not
  depend on the frequency, but the leakage per cycle does.

## Next steps

In order of impact, largest first:

1. **More MACs per cycle.** An engine that runs 4 lanes at once shares the dispatch,
   the counters and the clock over 4 MACs. This is the largest lever on the 878 fJ
   figure (how large must be measured).
2. **A configuration table that is not flip-flops.** The 1,024 configuration bits
   take about half of the engine's flip-flops. Already done in cell v0.1 (LUTRAM);
   see `docs/kernel.md`.
3. **Router outputs that hold their value.** For sparse traffic.
4. **A token register at the input of the engine, and the MAC in a DSP.** For Fmax
   and the number of cells in the FPGA. Already done in cell v0.1: Fmax
   66.6 → 94.6 MHz, LUTs −28%; see `docs/kernel.md`.
5. **Stage 4:** a mesh on the Nexys Video. Already done; see `docs/cell-board.md`.
   There a 7×7 mesh was built (78% of the LUTs, but 97% of the slices), so the
   estimate "≈ 67 cells by LUTs" above is too optimistic.

## How to repeat it

| Command | Result |
| --- | --- |
| `tools/test-cell.sh` | functional test of the RTL mesh against the simulator |
| `tools/measure-cell.sh` | the energy tables above (`CYCLES`, `TOKENS`, `MIN_CG`, `SRAM_READ_FJ` can be changed) |
| `tools/fpga-cell.sh` | Vivado synthesis (`PERIOD`, `MESH`) |
