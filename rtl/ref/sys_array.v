// SPDX-License-Identifier: Apache-2.0
// Reference for stage 6 (docs/comparison.md): a weight-stationary systolic
// array of N x N INT8 multiply-accumulate PEs, the way a TPU's matrix unit
// works. Written here for the comparison, measured with the same flow as the
// cell (tools/measure-sys.sh).
//
// PE (k, c) holds weight w[k][c]. An input vector x enters at the left,
// element x[k] on row k, and moves right one PE per cycle; partial sums move
// down one PE per cycle; column c delivers y[c] = sum over k of x[k] * w[k][c]
// at the bottom. Skew registers at the left edge and de-skew registers at
// the bottom let a whole vector go in, and a whole result come out, at once.
//
// Weights are double-buffered: every PE has two weight registers. A tile is
// loaded into one bank, one row per cycle shifting down the columns (row
// N-1 first), while the vectors of the other bank's tile flow. Each vector
// carries the bank it uses, so the switch from one tile to the next travels
// through the array with the data.
module sys_array #(
    parameter N = 16
) (
    input  wire            clk,
    input  wire            rst,
    // weight load: one row per cycle into bank w_bank
    input  wire            w_valid,
    input  wire            w_bank,
    input  wire [8*N-1:0]  w_row,
    // input vectors, one per cycle at most
    input  wire            x_valid,
    input  wire            x_bank,
    input  wire [8*N-1:0]  x_vec,
    // results, in the order of the vectors
    output wire            y_valid,
    output wire [32*N-1:0] y_vec
);
    // ---- left edge: row k delays its element by k cycles -----------------
    wire [N-1:0]   xv_in, xs_in;
    wire [8*N-1:0] x_in;
    genvar k, c;
    generate
        for (k = 0; k < N; k = k + 1) begin : skew
            if (k == 0) begin : d0
                assign xv_in[0] = x_valid;
                assign xs_in[0] = x_bank;
                assign x_in[7:0] = x_vec[7:0];
            end else begin : dk
                reg [k-1:0]   v;
                reg [k-1:0]   s;
                reg [8*k-1:0] d;
                integer j;
                always @(posedge clk) begin
                    if (rst) v <= 0;
                    else begin
                        v[0] <= x_valid;
                        for (j = 1; j < k; j = j + 1) v[j] <= v[j-1];
                    end
                    if (x_valid) begin
                        s[0] <= x_bank;
                        d[7:0] <= x_vec[8*k +: 8];
                    end
                    for (j = 1; j < k; j = j + 1)
                        if (v[j-1]) begin
                            s[j] <= s[j-1];
                            d[8*j +: 8] <= d[8*(j-1) +: 8];
                        end
                end
                assign xv_in[k] = v[k-1];
                assign xs_in[k] = s[k-1];
                assign x_in[8*k +: 8] = d[8*(k-1) +: 8];
            end
        end
    endgenerate

    // ---- the PE grid ------------------------------------------------------
    // xh*: horizontal (x, its valid, its bank); w*: weight chain down a
    // column; p*: partial sums down a column.
    wire [N*(N+1)-1:0]     xv_h, xs_h;
    wire [8*N*(N+1)-1:0]   x_h;
    wire [8*(N+1)*N-1:0]   w_d;
    wire [(N+1)*N-1:0]     pv_d;
    wire [32*(N+1)*N-1:0]  p_d;
    generate
        for (k = 0; k < N; k = k + 1) begin : row
            assign xv_h[k*(N+1)]          = xv_in[k];
            assign xs_h[k*(N+1)]          = xs_in[k];
            assign x_h[8*k*(N+1) +: 8]    = x_in[8*k +: 8];
            for (c = 0; c < N; c = c + 1) begin : col
                if (k == 0) begin : top
                    assign w_d[8*c +: 8]   = w_row[8*c +: 8];
                    assign pv_d[c]         = 1'b0;
                    assign p_d[32*c +: 32] = 32'd0;
                end
                sys_pe pe (
                    .clk(clk), .rst(rst),
                    .w_load(w_valid), .w_bank(w_bank),
                    .w_in(w_d[8*(k*N + c) +: 8]), .w_out(w_d[8*((k+1)*N + c) +: 8]),
                    .xv(xv_h[k*(N+1) + c]), .xs(xs_h[k*(N+1) + c]), .x(x_h[8*(k*(N+1) + c) +: 8]),
                    .xv_o(xv_h[k*(N+1) + c + 1]), .xs_o(xs_h[k*(N+1) + c + 1]),
                    .x_o(x_h[8*(k*(N+1) + c + 1) +: 8]),
                    .p_in(p_d[32*(k*N + c) +: 32]),
                    .pv_o(pv_d[(k+1)*N + c]), .p_o(p_d[32*((k+1)*N + c) +: 32]));
            end
        end
    endgenerate

    // ---- bottom edge: column c delays its result by N-1-c cycles ---------
    wire [N-1:0] yv;
    generate
        for (c = 0; c < N; c = c + 1) begin : deskew
            localparam D = N - 1 - c;
            wire        v0 = pv_d[N*N + c];
            wire [31:0] p0 = p_d[32*(N*N + c) +: 32];
            if (D == 0) begin : d0
                assign yv[c] = v0;
                assign y_vec[32*c +: 32] = p0;
            end else begin : dk
                reg [D-1:0]    v;
                reg [32*D-1:0] d;
                integer j;
                always @(posedge clk) begin
                    if (rst) v <= 0;
                    else begin
                        v[0] <= v0;
                        for (j = 1; j < D; j = j + 1) v[j] <= v[j-1];
                    end
                    if (v0) d[31:0] <= p0;
                    for (j = 1; j < D; j = j + 1)
                        if (v[j-1]) d[32*j +: 32] <= d[32*(j-1) +: 32];
                end
                assign yv[c] = v[D-1];
                assign y_vec[32*c +: 32] = d[32*(D-1) +: 32];
            end
        end
    endgenerate
    assign y_valid = yv[0];
endmodule

// One PE: two weight registers, x moving right, the partial sum moving down.
module sys_pe (
    input  wire        clk,
    input  wire        rst,
    input  wire        w_load,
    input  wire        w_bank,
    input  wire [7:0]  w_in,
    output wire [7:0]  w_out,
    input  wire        xv,
    input  wire        xs,
    input  wire [7:0]  x,
    output reg         xv_o,
    output reg         xs_o,
    output reg  [7:0]  x_o,
    input  wire [31:0] p_in,
    output reg         pv_o,
    output reg  [31:0] p_o
);
    reg [7:0] w0, w1;
    always @(posedge clk) begin
        if (w_load & ~w_bank) w0 <= w_in;
        if (w_load &  w_bank) w1 <= w_in;
    end
    assign w_out = w_bank ? w1 : w0;

    wire [7:0]         w    = xs ? w1 : w0;
    wire signed [15:0] prod = $signed(x) * $signed(w);
    always @(posedge clk) begin
        if (rst) begin
            xv_o <= 1'b0;
            pv_o <= 1'b0;
        end else begin
            xv_o <= xv;
            pv_o <= xv;
        end
        if (xv) begin
            xs_o <= xs;
            x_o  <= x;
            p_o  <= p_in + {{16{prod[15]}}, prod};
        end
    end
endmodule
