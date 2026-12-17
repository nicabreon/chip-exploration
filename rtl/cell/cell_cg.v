// SPDX-License-Identifier: Apache-2.0
// Clock gate for a whole block (stage 3): gclk runs only while en is high,
// so a block with nothing to do takes no clock at all. A latch open while
// clk is low holds en, so gclk has no glitches (an integrated clock gate).
//
// The ASAP7 energy flow (tools/measure-cell.sh) replaces this module by an
// ICGx1 cell. Synthesis for the FPGA (SYNTHESIS defined) makes it a wire:
// clock gating on an FPGA belongs in its clock buffers. Either way the
// function is the same, because a block whose gate is off has nothing to
// change.
module cell_cg (
    input  wire clk,
    input  wire en,
    output wire gclk
);
`ifdef SYNTHESIS
    assign gclk = clk;
`else
    reg q = 1'b0;
    always @* if (!clk) q = en;
    assign gclk = clk & q;
`endif
endmodule
