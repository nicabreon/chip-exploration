// SPDX-License-Identifier: Apache-2.0
// Drives sys_array at 1 GHz for the energy count (tools/measure-sys.sh).
// TILES tiles of random INT8 weights, BATCH random INT8 vectors through each;
// every result is checked against the sum computed here.
//
// The weights of tile t go to bank t % 2 while tile t-1's vectors flow; a
// bank is reloaded only once the vectors of the tile before have left the
// array. Vectors of tile t start once its weights are in.
//
// Prints cycles (first weight row to last result), MACs, SRAM traffic
// (weight rows, input vectors, results; 128 bits each, 4 results a
// line), errors and a checksum of the results; RTL and netlist must agree.
// Defines: VCD, N, BATCH, TILES, GATE.
`timescale 1ns / 1ps
module tb;
    localparam N = `N, B = `BATCH, T = `TILES;
    reg            clk = 1'b0, rst = 1'b1;
    reg            w_valid = 1'b0, w_bank = 1'b0, x_valid = 1'b0, x_bank = 1'b0;
    reg  [8*N-1:0] w_row = 0, x_vec = 0;
    wire           y_valid;
    wire [32*N-1:0] y_vec;

`ifdef GATE
    sys_array dut (
`else
    sys_array #(.N(N)) dut (
`endif
        .clk(clk), .rst(rst), .w_valid(w_valid), .w_bank(w_bank), .w_row(w_row),
        .x_valid(x_valid), .x_bank(x_bank), .x_vec(x_vec), .y_valid(y_valid), .y_vec(y_vec));

    always #0.5 clk = ~clk;

    reg [7:0]  wm [0:T*N*N-1];   // wm[(t*N + k)*N + c]
    reg [7:0]  xm [0:T*B*N-1];   // xm[(t*B + b)*N + k]
    reg [31:0] ym [0:T*B*N-1];   // expected, ym[(t*B + b)*N + c]
    integer t, b, k, c, r, pr;
    integer cycle = 0, first = -1, last_y = 0;
    integer loaded [0:T-1];      // cycle at which tile t's weights are in, or -1
    integer last_x [0:T-1];      // cycle of tile t's last vector, or -1
    integer outs = 0, errors = 0;
    reg [31:0] sum = 32'd0;

    initial begin
        for (t = 0; t < T; t = t + 1) begin
            loaded[t] = -1;
            last_x[t] = -1;
            for (k = 0; k < N*N; k = k + 1) wm[t*N*N + k] = $random;
            for (k = 0; k < B*N; k = k + 1) xm[t*B*N + k] = $random;
            for (b = 0; b < B; b = b + 1)
                for (c = 0; c < N; c = c + 1) begin
                    ym[(t*B + b)*N + c] = 32'd0;
                    for (k = 0; k < N; k = k + 1) begin
                        // a signed product on its own: mixed with the
                        // unsigned sum, Verilog would zero-extend the bytes
                        pr = $signed(xm[(t*B + b)*N + k]) * $signed(wm[(t*N + k)*N + c]);
                        ym[(t*B + b)*N + c] = ym[(t*B + b)*N + c] + pr;
                    end
                end
        end
    end

    always @(posedge clk) cycle = cycle + 1;

    // Loader: tile t into bank t % 2, row N-1 first.
    integer lt;
    initial begin
        repeat (4) @(negedge clk);
        rst = 1'b0;
        repeat (4) @(negedge clk);
        $dumpfile(`VCD);
        $dumpvars(1, dut);
        first = cycle;
        for (lt = 0; lt < T; lt = lt + 1) begin
            if (lt >= 2) begin
                while (last_x[lt-2] < 0) @(negedge clk);
                while (cycle < last_x[lt-2] + 2*N + 2) @(negedge clk);
            end
            for (r = N - 1; r >= 0; r = r - 1) begin
                w_valid = 1'b1;
                w_bank  = lt[0];
                for (c = 0; c < N; c = c + 1) w_row[8*c +: 8] = wm[(lt*N + r)*N + c];
                @(negedge clk);
            end
            w_valid = 1'b0;
            loaded[lt] = cycle;
        end
    end

    // Streamer: the vectors of tile t, once its weights are in.
    integer st, sb;
    initial begin
        repeat (8) @(negedge clk);
        for (st = 0; st < T; st = st + 1) begin
            while (loaded[st] < 0) @(negedge clk);
            for (sb = 0; sb < B; sb = sb + 1) begin
                x_valid = 1'b1;
                x_bank  = st[0];
                for (k = 0; k < N; k = k + 1) x_vec[8*k +: 8] = xm[(st*B + sb)*N + k];
                @(negedge clk);
            end
            x_valid = 1'b0;
            last_x[st] = cycle;
        end
    end

    // Results arrive in the order of the vectors.
    integer yi;
    always @(posedge clk) begin
        if (!rst && y_valid) begin
            for (yi = 0; yi < N; yi = yi + 1) begin
                if (y_vec[32*yi +: 32] !== ym[outs*N + yi]) errors = errors + 1;
                sum = {sum[30:0], sum[31]} ^ y_vec[32*yi +: 32];
            end
            outs = outs + 1;
            last_y = cycle;
            if (outs == T*B) begin
                $display("cycles %0d macs %0d wreads %0d xreads %0d outs %0d errors %0d checksum %h",
                         last_y - first, T*B*N*N, T*N, T*B, T*B*N, errors, sum);
                $finish;
            end
        end
    end

    initial begin
        #(1000 * (T * (B + 4*N) + 100));
        $display("TIMEOUT outs %0d", outs);
        $finish;
    end
endmodule
