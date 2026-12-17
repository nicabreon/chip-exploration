// SPDX-License-Identifier: Apache-2.0
// UART transmitter, 8 data bits, no parity, one stop bit. DIV clock cycles
// per bit (50 MHz / 115200 baud = 434).
module uart_tx #(
    parameter DIV = 434
) (
    input  wire       clk,
    input  wire       rst,
    input  wire       valid,
    input  wire [7:0] data,
    output wire       ready,
    output reg        tx = 1'b1
);
    reg [9:0]  shift = 10'h3ff;
    reg [3:0]  bits = 4'd0;
    reg [15:0] count = 16'd0;
    assign ready = (bits == 4'd0);

    always @(posedge clk) begin
        if (rst) begin
            bits <= 4'd0;
            tx   <= 1'b1;
        end else if (bits == 4'd0) begin
            if (valid) begin
                shift <= {1'b1, data, 1'b0};  // stop, data (LSB first), start
                bits  <= 4'd10;
                count <= 16'd0;
            end
        end else if (count == DIV - 1) begin
            count <= 16'd0;
            bits  <= bits - 4'd1;
            shift <= {1'b1, shift[9:1]};
        end else begin
            count <= count + 16'd1;
        end
        if (!rst && bits != 4'd0) tx <= shift[0];
    end
endmodule
