// SPDX-License-Identifier: Apache-2.0
// Five-port router of one cell: north, east, south, west and the cell itself.
//
// Every cycle each input port registers one flit and each output port picks
// one registered input and registers it again, so one cycle moves five flits
// one hop each. A flit is 32 data bits plus 4 control bits (valid, last and a
// 2-bit class). The route select stands in for the routing decision; it is
// registered with the flits.
//
// Measured by tools/measure-energy.sh. The wire to the neighbour is not part
// of this module: its energy is added from its length.
module router5 #(
    parameter W = 36
) (
    input  wire           clk,
    input  wire [5*W-1:0] in_flat,
    input  wire [14:0]    sel_flat,
    output wire [5*W-1:0] out_flat
);
    reg [5*W-1:0] in_r;
    reg [14:0]    sel_r;

    always @(posedge clk) begin
        in_r  <= in_flat;
        sel_r <= sel_flat;
    end

    genvar o;
    generate
        for (o = 0; o < 5; o = o + 1) begin : port
            reg [W-1:0] pick;
            reg [W-1:0] q;
            always @* begin
                case (sel_r[3*o +: 3])
                    3'd1:    pick = in_r[1*W +: W];
                    3'd2:    pick = in_r[2*W +: W];
                    3'd3:    pick = in_r[3*W +: W];
                    3'd4:    pick = in_r[4*W +: W];
                    default: pick = in_r[0*W +: W];
                endcase
            end
            always @(posedge clk) q <= pick;
            assign out_flat[o*W +: W] = q;
        end
    endgenerate
endmodule
