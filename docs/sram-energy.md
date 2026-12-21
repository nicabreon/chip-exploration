# Read energy of the cell's local SRAM

## Question

Stage 2 showed that communication between cells is only about 1% of the energy of an
AI layer, but local SRAM reads were not yet counted. Every MAC reads one weight from
the memory of its cell. If that read is expensive, the advantage of "large data stays
still" can be used up inside the cell itself.

## How it was measured

- **Tool:** CACTI 7, an analytical memory model from HP Labs.
  - Version: commit `1ffd8df` from github.com/HewlettPackard/cacti.
  - Compiled locally in `~/.local/src/cacti`. It is not in the repository, because its
    licence forbids selling CACTI.
  - `tools/measure-sram.sh` takes CACTI's own example `cache.cfg` and only replaces the
    keys that need it. A template written from scratch makes CACTI stop with a floating
    point exception.
- **Circuit modelled:** a scratchpad SRAM (`ram`), one port, without tags and without
  ECC, optimised for dynamic energy.
- **Sizes:** 1, 4, 16, and 64 KiB, with read widths of 32, 64, and 128 bits.
- **Nodes:** 22, 32, and 45 nm. A 16 nm node exists in CACTI, but its path is disabled
  in the code of this version, so 22 nm is the smallest.
- **Transistor types:**
  - `itrs-hp` for the bit cells and the periphery;
  - `itrs-lop` for both;
  - `itrs-lstp` for the bit cells with `itrs-lop` periphery. This is the one used:
    low-leakage bit cells and low-power periphery, a common choice for SRAM.
- **Temperature:** 360 K (the default of the CACTI example) and 300 K.

## Scaling to 7 nm (assumption)

The stage 1 and 2 figures come from ASAP7 (7 nm, 0.7 V); the smallest in CACTI is
22 nm (0.8 V). The read energy is multiplied by **0.35**:

- (0.7/0.8)² = 0.77 for the voltage;
- 0.45 for the capacitance.

A reasonable range is 0.25–0.5. CACTI's own trend from 45 to 32 to 22 nm shows the
capacitance shrinking by about 0.67× per node, but shrinking after 22 nm is slower.
The results below are computed at all three factors.

## Results

### Dynamic read energy, 22 nm, `itrs-lstp` cells, `itrs-lop` periphery (modelled by CACTI)

| Size | 32-bit read | 128-bit read | Access time (128 bits) | Area (128 bits) |
| --- | --- | --- | --- | --- |
| 1 KiB | 136 fJ | 489 fJ | 0.23 ns | 1,269 µm² |
| 4 KiB | 294 fJ | 711 fJ | 0.52 ns | 4,272 µm² |
| 16 KiB | 658 fJ | 1,542 fJ | 0.85 ns | 15,992 µm² |
| 64 KiB | 1,438 fJ | 3,071 fJ | 2.31 ns | 60,532 µm² |

### A 16 KiB cell compared with the stage 1 figures (scale 0.35, range 0.25–0.5)

| Event | Energy |
| --- | --- |
| 32-bit read through a 32-bit port | 230 fJ (165–329) |
| 128-bit read | 540 fJ (386–771) |
| One INT8 weight when 128 bits are read at once (16 weights) | 34 fJ (24–48) |
| One INT8 weight when each weight is read on its own through a 32-bit port | 230 fJ (165–329) |
| One INT8 MAC (stage 1, measured) | 221 fJ |
| One hop of a 32-bit flit to a neighbour, 100 µm wire (stage 1) | 293 fJ |

### Energy shares with SRAM reads included (simulator, scale 0.35)

Every operation pays for reading the fixed data that belongs to its own cell: weights,
`x`, and the elements being summed. Values that arrive as tokens from other nodes are
not yet counted, because that is part of the dataflow trigger (stage 3).

| Workload | Operations | SRAM reads | Communication |
| --- | --- | --- | --- |
| AI layer, 128×128 weight block (16 KiB) | 86% | 13% | 1.1% |
| AI layer, 8×8 weight block (64 B) | 74% | 11% | 15% |
| axpy (`mac32`) | 87% | 13% | 0.1% |
| Reduction (`add32`) | 65% | 35% | 0.1% |
| FFT 32×32 cells | 48% | 0.8% | 51% |

Energy per INT8 MAC with a 16 KiB block: 248 / 258 / 272 fJ for factors of
0.25 / 0.35 / 0.5. Weight reads contribute 24–48 fJ and hops 2.9 fJ.

### Leakage, 16 KiB, 22 nm, unscaled (modelled by CACTI)

| Temperature | Leakage per cell | Per cycle at 1 GHz | 4 million cells |
| --- | --- | --- | --- |
| 300 K | 0.02–0.05 mW | 20–48 fJ | 80–190 W |
| 360 K | 1.2–2.9 mW | 1.2–2.9 pJ | 4.8–11.5 kW |

The range in this table is the 128-bit read organisation against the 32-bit one.

## What it means

1. **Reading local weights adds about 13% to the energy of an AI layer.** This
   contribution is much larger than the communication between cells, which is only 1%.
   The stage 2 conclusion still holds: an AI layer on the sea of cells is dominated by
   the energy of the MACs themselves, not by data movement.
2. **The condition: reads must be wide.**
   - If weights are read one by one through a narrow port, one read (230 fJ) costs as
     much as its MAC, and the energy per MAC almost doubles.
   - The design rule for the cell RTL in stage 3: the SRAM is read 128 bits at a time
     into a small register, which is then used by the next 16 MACs.
3. **One hop to a neighbour is roughly 1.3–2.2 times a 32-bit read from the cell's own
   16 KiB SRAM.** So fetching data from a neighbouring cell is almost as cheap as
   reading its own memory. This is the basis of the concept, and now there are figures
   for it.
   - The comparison on a CPU: a DRAM read is about 640 pJ, according to Horowitz's
     figure as I remember it, not yet checked. That is thousands of times more.
4. **Leakage is the largest new risk.**
   - At 360 K, a 16 KiB SRAM leaks 1.2–2.9 pJ per cycle. That is 5–13 times the energy
     of one MAC, in every cell that is on.
   - At 300 K its leakage is 60 times smaller.
   - The power switches in the concept only help cells that are idle, not cells that
     are working.
   - Wafer cooling and the choice of bit cell (high Vt, low retention voltage) help
     decide whether this concept saves energy.
   - These leakage figures are the least certain: ITRS transistors at 22 nm, not yet
     FinFET at 7 nm, unscaled.
5. **Area: 16 KiB at 22 nm is about 16,000 µm².** With an area scale of about 0.27× to
   7 nm (assumption), the result is about 4,300 µm², a square of roughly 66 µm. The
   router (171 µm²) and the INT8 MAC (58 µm²) are small next to it. A distance between
   cells of about 70–100 µm is reasonable, so the 100 µm wire assumption in stages 1
   and 2 is not optimistic.

## Cross-checks and limits

| Item | Status |
| --- | --- |
| CACTI against Horowitz's 45 nm figures | CACTI at 45 nm, 8 KiB, 64-bit read is about 2.8 pJ (interpolated between 4 and 16 KiB). Horowitz's figure as I remember it, not yet checked: about 10 pJ. CACTI may underestimate by up to about 3.5×. If so, a weight read becomes about 120 fJ per MAC; the energy per MAC is about 345 fJ, and communication stays at about 1% |
| Scaling 22 → 7 nm | Assumption of 0.35, range 0.25–0.5; all main results are computed at all three |
| Leakage | Not scaled; very sensitive to temperature; ITRS transistors, not FinFET |
| Narrow reads sharing a wide read | Taken as perfect in the simulator (16 weights per 128-bit read) |
| Dataflow tokens | Token storage and matching are not yet counted; measured in the stage 3 RTL |
| SRAM writes | Not counted; the test workloads only read fixed data |

## Next steps

Stage 3 is the RTL of one cell. It contains:

- an ALU;
- a buffer register for 128-bit SRAM reads;
- a dataflow trigger table;
- a router with one register stage and clock gating.

Its energy is measured with the stage 1 tools, and the SRAM is represented by the CACTI
figures in this document.
