# The energy of one hop against one operation (stage 1)

## Question

The sea of cells moves data between neighbouring cells, not through a shared cache
and bus. This concept only makes sense if one hop to a neighbouring cell is not much
more expensive than the operation done on that data. This stage measures both on the
same cell library.

## How it was measured

Run `tools/measure-energy.sh`. For each circuit, the steps are as follows.

1. yosys 0.71 maps the RTL to ASAP7. The library used is RVT at the TT corner and
   0.7 V. All flip-flops use `DFFHQNx1`. Without a restriction, `dfflibmap` picks
   the x4 variant, which raises the hop energy by about 10%.
2. iverilog 12 runs the gate-level netlist at 1 GHz. The data is random and there
   are no idle cycles. The simulation model of each cell is made from the
   `function` and `ff` groups in Liberty by `tools/liberty.py`.
3. The RTL and the netlist are given the same stimulus. The checksums of their
   outputs must be equal; if not, the script stops. All four circuits pass.
4. `tools/liberty.py` computes the energy from the number of signal changes in the
   VCD. There are three components.
   - Switching: ½·C·V² for every change, with C from the capacitance of the
     destination pins.
   - Internal: from the Liberty `internal_power` tables, the average of rise and
     fall, summed for the VDD and VSS pins.
   - Leakage: the value from Liberty times the cycle time.
5. The energy of the wire to the neighbouring cell is added analytically: the number
   of wire bits that change per hop × ½·C·V², with C = 0.2 fF/µm × length.

| Circuit | Contents | Unit of "one operation" |
| --- | --- | --- |
| `router5` | Five-way router (north, east, south, west, own cell). 36-bit flit (32 data + 4 control). Input register, 5:1 mux per output, output register. | One flit moves forward one hop. All five ports are full every cycle. |
| `add32` | 32-bit adder, operands and result registered | One addition |
| `mac8` | INT8 multiply-add into a 32-bit accumulator (the AI inference operation) | One MAC |
| `mac32` | 32-bit multiply-add (lower 32 bits of the product) | One MAC |

All circuits have registers at their inputs and outputs. That way the clock energy is
counted in the same way on both sides.

## Results (measured, 10,000 cycles)

Energy per hop for one 32+4-bit flit, with a wire of 0.2 fF/µm (assumption):

| Wire length per hop | Wire energy | Total hop energy | Hop / `add32` | Hop / `mac8` | Hop / `mac32` |
| --- | --- | --- | --- | --- | --- |
| 50 µm | 44 fJ | 249 fJ | 0.97 | 1.13 | 0.27 |
| 100 µm | 88 fJ | 293 fJ | 1.15 | 1.33 | 0.31 |
| 200 µm | 176 fJ | 382 fJ | 1.49 | 1.73 | 0.41 |
| 1,000 µm (express path) | 882 fJ | 1,087 fJ | 4.25 | 4.92 | 1.16 |

Breakdown per circuit. The "register" column is the clock pins plus the D and Q
energy of the flip-flops; the rest is logic and its local wires.

| Circuit | fJ per operation | Register | Clock pins only | Cell count | Area |
| --- | --- | --- | --- | --- | --- |
| `router5` (per hop, without the wire between cells) | 205 | 152 (74%) | 104 | 1,055 | 171 µm² |
| `add32` | 256 | 195 (76%) | 133 | 245 | 42 µm² |
| `mac8` | 221 | 86 (39%) | 67 | 555 | 58 µm² |
| `mac32` | 937 | 194 (21%) | 133 | 2,487 | 264 µm² |

Leakage at the TT RVT corner is below 0.3 fJ per operation for all circuits, so it can
be ignored at 1 GHz.

Sensitivity (measured):

- 2,000 against 10,000 cycles: the results differ by less than 0.3%.
- Input slew of 20 against 50 ps: less than 0.5%.

These two assumptions do not move the results. The wire assumption is another matter:
the results are directly proportional to the capacitance per µm.

## What it means

1. **One hop to a neighbour costs roughly as much as one 32-bit addition**, or 1.3×
   one INT8 MAC at a distance of 100 µm. A hop is not cheap, but it is not many times
   more expensive either. The concept passes this stage, with one condition: every
   value that is moved must be used several times before it moves again.
   - Energy per operation = E_op + h × E_hop, with h = hops per operation.
   - For an INT8 MAC at 100 µm, h = 0.25 gives a communication share of about 25%,
     while h = 1 gives about 57%.
   - **Proposed gate for stage 2:** the simulator must show h ≤ 0.25 on AI work. This
     is a proposal, not a decision.
2. **The real comparison is a memory access, not the ALU.** In an ordinary processor,
   one operand from the L1 cache is much more expensive than its operation. Horowitz's
   figures for 45 nm, from memory and not yet rechecked: reading 32 bits from an 8 KB
   SRAM is about 10 pJ, while a 32-bit addition is about 0.1 pJ. If a ratio like that
   holds at 7 nm, one hop (about 1× an addition) is much cheaper than one cache access.
   This stage does **not** measure SRAM, so this claim is not yet proven.
3. **Router energy is dominated by registers, not wires.** Registers contribute 74% of
   the router energy, and half of it is clock pins. A 100 µm wire is only about 30% of
   the energy of one hop. Three improvements that need to be measured in stage 3:
   - one register stage per hop, not two (input and output);
   - clock gating per port when there is no flit, because real traffic is not 100%;
   - express paths that pass several cells without a register in every cell.
4. **A 1 mm express path costs about 4× an addition** and is dominated by the wire.
   That is still cheaper than ten short hops (about 2.9 pJ), provided the repeaters do
   not add much. Repeaters are not yet counted.

## Assumptions and limits

| Item | Value | Status | Direction of the error |
| --- | --- | --- | --- |
| Capacitance of the wire between cells | 0.2 fF/µm | Assumption, a common figure for middle metal; not from the ASAP7 technology files | Wire energy is directly proportional |
| Distance between cells | 50–1,000 µm | Assumption; the cell size is not yet decided | — |
| Local wires inside a circuit | 0.2 fF per destination pin | Assumption, without place-and-route | All circuits are slightly underestimated |
| Glitches | Not counted (simulation without delays) | Tool limit | The multipliers are underestimated the most; the hop/MAC ratio is too high, so this result is conservative with respect to the concept |
| Clock tree | Not counted; clock pins only | Tool limit | All circuits with registers are underestimated |
| Data | Random, about 50% of bits change per cycle | Assumption | Real data changes less often on both sides |
| Utilisation | All router ports full every cycle | Assumption | Energy per hop at low load without clock gating is higher |
| Router | One flit per port, no queue buffers, no allocation or flow control | Simplification | A real router is more expensive |
| `when` conditions in `internal_power` | Averaged | Simplification | Small |
| Library | ASAP7 is an academic predictive PDK, not a foundry process | Limit | Absolute figures can be off; ratios are more trustworthy |
| Express path repeaters | Not counted | Limit | The 1 mm path is underestimated |
| Local SRAM of the cell | Not measured; the open ASAP7 does not include an SRAM power model | Gap | Point 2 above is not yet proven |

## Next steps

- **Stage 2** (cell simulator): measure h, the hops per operation, for four test
  workloads, then use the energy figures above to compute the communication share.
- **Stage 3** (RTL of one cell): measure the router again with one register stage and
  clock gating.
- SRAM read energy needs a memory model. The options: an analytical model (for example
  CACTI) or an open SRAM compiler. Both need to be downloaded, so ask the owner first.
