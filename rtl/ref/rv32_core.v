// SPDX-License-Identifier: Apache-2.0
// Reference in-order CPU for stage 6 B (docs/pembanding.md): RV32I, the
// classic five stages IF ID EX MEM WB, written fresh for the comparison.
//
// - Instruction and data memory are synchronous SRAM ports (address in one
//   cycle, data the next), as a 16 KiB cache that always hits would be.
//   IF presents the PC; the word arrives in ID.
// - Loads and stores present their address in EX; load data arrives in MEM.
// - Branches and jumps resolve in EX, predicted not taken: a taken one
//   costs two cycles. A load followed by a user of its result costs one.
// - Full forwarding from MEM and WB into EX; the register file (flip-flops)
//   writes through to ID.
// - FENCE, ECALL, EBREAK and CSR instructions execute as no-ops.
module rv32_core (
    input  wire        clk,
    input  wire        rst,
    output wire [31:0] imem_addr,
    output wire        imem_en,
    input  wire [31:0] imem_rdata,
    output wire [31:0] dmem_addr,
    output wire        dmem_en,
    output wire [3:0]  dmem_we,
    output wire [31:0] dmem_wdata,
    input  wire [31:0] dmem_rdata,
    output wire        retire
);
    localparam [6:0] OP_LUI = 7'b0110111, OP_AUIPC = 7'b0010111, OP_JAL = 7'b1101111,
                     OP_JALR = 7'b1100111, OP_BR = 7'b1100011, OP_LD = 7'b0000011,
                     OP_ST = 7'b0100011, OP_IMM = 7'b0010011, OP_REG = 7'b0110011;

    // ---------------------------------------------------------------- IF
    reg  [31:0] pc_f, pc_d;
    reg         valid_d;
    wire        stall;            // load-use, holds IF and ID
    wire        redir;            // taken branch or jump in EX
    wire [31:0] redir_pc;

    assign imem_addr = pc_f;
    assign imem_en = ~stall;

    always @(posedge clk) begin
        if (rst) begin
            pc_f <= 32'd0;
            valid_d <= 1'b0;
        end else if (redir) begin
            pc_f <= redir_pc;
            valid_d <= 1'b0;
        end else if (!stall) begin
            pc_f <= pc_f + 32'd4;
            pc_d <= pc_f;
            valid_d <= 1'b1;
        end
    end

    // ---------------------------------------------------------------- ID
    wire [31:0] ins = imem_rdata;
    wire [6:0]  opc = ins[6:0];
    wire [4:0]  rd_d = ins[11:7], rs1_d = ins[19:15], rs2_d = ins[24:20];
    wire [2:0]  f3_d = ins[14:12];
    wire [31:0] imm_i = {{20{ins[31]}}, ins[31:20]};
    wire [31:0] imm_s = {{20{ins[31]}}, ins[31:25], ins[11:7]};
    wire [31:0] imm_b = {{19{ins[31]}}, ins[31], ins[7], ins[30:25], ins[11:8], 1'b0};
    wire [31:0] imm_u = {ins[31:12], 12'd0};
    wire [31:0] imm_j = {{11{ins[31]}}, ins[31], ins[19:12], ins[20], ins[30:21], 1'b0};

    wire d_lui = opc == OP_LUI, d_auipc = opc == OP_AUIPC, d_jal = opc == OP_JAL;
    wire d_jalr = opc == OP_JALR, d_br = opc == OP_BR, d_ld = opc == OP_LD;
    wire d_st = opc == OP_ST, d_imm = opc == OP_IMM, d_reg = opc == OP_REG;
    wire use1 = d_jalr | d_br | d_ld | d_st | d_imm | d_reg;
    wire use2 = d_br | d_st | d_reg;
    wire wen_d = (d_lui | d_auipc | d_jal | d_jalr | d_ld | d_imm | d_reg) & (rd_d != 5'd0);
    wire [31:0] imm_d = d_st ? imm_s : d_br ? imm_b : (d_lui | d_auipc) ? imm_u : d_jal ? imm_j : imm_i;
    // ALU function {alternate, funct3}: SUB and SRA/SRAI set the alternate bit
    wire [3:0] fn_d = d_reg ? {ins[30], f3_d} : d_imm ? {(f3_d == 3'b101) & ins[30], f3_d} : 4'b0000;

    reg  [31:0] rf [1:31];
    reg         wen_w;
    reg  [4:0]  rd_w;
    reg  [31:0] res_w;
    wire [31:0] rv1_d = (rs1_d == 5'd0) ? 32'd0 : (wen_w && rd_w == rs1_d) ? res_w : rf[rs1_d];
    wire [31:0] rv2_d = (rs2_d == 5'd0) ? 32'd0 : (wen_w && rd_w == rs2_d) ? res_w : rf[rs2_d];

    reg         valid_e, ld_e, st_e, br_e, jal_e, jalr_e, lui_e, auipc_e, wen_e;
    reg  [4:0]  rd_e, rs1_e, rs2_e;
    reg  [2:0]  f3_e;
    reg  [3:0]  fn_e;
    reg  [31:0] pc_e, imm_e, rv1_e, rv2_e;

    assign stall = valid_d & valid_e & ld_e & wen_e &
                   ((use1 & (rs1_d == rd_e)) | (use2 & (rs2_d == rd_e)));

    always @(posedge clk) begin
        if (rst || redir || stall || !valid_d) begin
            valid_e <= 1'b0;
            wen_e <= 1'b0;
            ld_e <= 1'b0;
            st_e <= 1'b0;
            br_e <= 1'b0;
            jal_e <= 1'b0;
            jalr_e <= 1'b0;
        end else begin
            valid_e <= 1'b1;
            {ld_e, st_e, br_e, jal_e, jalr_e, lui_e, auipc_e} <= {d_ld, d_st, d_br, d_jal, d_jalr, d_lui, d_auipc};
            wen_e <= wen_d;
            rd_e <= rd_d;
            rs1_e <= rs1_d;
            rs2_e <= rs2_d;
            f3_e <= f3_d;
            fn_e <= fn_d;
            pc_e <= pc_d;
            imm_e <= imm_d;
            rv1_e <= rv1_d;
            rv2_e <= rv2_d;
        end
    end

    // ---------------------------------------------------------------- EX
    reg         valid_m, wen_m, ld_m;
    reg  [4:0]  rd_m;
    reg  [2:0]  f3_m;
    reg  [1:0]  lo_m;
    reg  [31:0] alu_m;
    wire [31:0] res_m;

    wire [31:0] fa = (wen_m && rd_m == rs1_e) ? res_m : (wen_w && rd_w == rs1_e) ? res_w : rv1_e;
    wire [31:0] fb = (wen_m && rd_m == rs2_e) ? res_m : (wen_w && rd_w == rs2_e) ? res_w : rv2_e;
    // operand B is the immediate except for register-register ALU ops
    reg         reg_e;
    always @(posedge clk) if (!(rst || redir || stall || !valid_d)) reg_e <= d_reg;
    wire [31:0] a = lui_e ? 32'd0 : auipc_e ? pc_e : fa;
    wire [31:0] b = reg_e ? fb : imm_e;
    wire [31:0] sum = a + ((reg_e && fn_e[3]) ? ~b + 32'd1 : b);
    wire [4:0]  sh = b[4:0];
    reg  [31:0] alu;
    always @(*) begin
        case (fn_e[2:0])
            3'b000: alu = sum;
            3'b001: alu = a << sh;
            3'b010: alu = {31'd0, $signed(a) < $signed(b)};
            3'b011: alu = {31'd0, a < b};
            3'b100: alu = a ^ b;
            3'b101: alu = fn_e[3] ? $signed($signed(a) >>> sh) : a >> sh;
            3'b110: alu = a | b;
            default: alu = a & b;
        endcase
    end
    wire eq = fa == fb, lt = $signed(fa) < $signed(fb), ltu = fa < fb;
    reg  cond;
    always @(*) begin
        case (f3_e)
            3'b000: cond = eq;
            3'b001: cond = ~eq;
            3'b100: cond = lt;
            3'b101: cond = ~lt;
            3'b110: cond = ltu;
            default: cond = ~ltu;
        endcase
    end
    assign redir = valid_e & (jal_e | jalr_e | (br_e & cond));
    assign redir_pc = jalr_e ? ((fa + imm_e) & ~32'd1) : pc_e + imm_e;

    wire [31:0] ea = fa + imm_e;
    assign dmem_addr = ea;
    assign dmem_en = valid_e & (ld_e | st_e);
    assign dmem_we = !st_e ? 4'b0000 :
                     f3_e[1:0] == 2'b00 ? (4'b0001 << ea[1:0]) :
                     f3_e[1:0] == 2'b01 ? (ea[1] ? 4'b1100 : 4'b0011) : 4'b1111;
    assign dmem_wdata = f3_e[1:0] == 2'b00 ? {4{fb[7:0]}} :
                        f3_e[1:0] == 2'b01 ? {2{fb[15:0]}} : fb;

    always @(posedge clk) begin
        if (rst) begin
            valid_m <= 1'b0;
            wen_m <= 1'b0;
        end else begin
            valid_m <= valid_e;
            wen_m <= valid_e & wen_e;
            ld_m <= ld_e;
            rd_m <= rd_e;
            f3_m <= f3_e;
            lo_m <= ea[1:0];
            alu_m <= (jal_e | jalr_e) ? pc_e + 32'd4 : ld_e ? ea : alu;
        end
    end

    // ---------------------------------------------------------------- MEM
    wire [31:0] lw = dmem_rdata >> {lo_m, 3'b000};
    wire [31:0] ld = f3_m == 3'b000 ? {{24{lw[7]}}, lw[7:0]} :
                     f3_m == 3'b001 ? {{16{lw[15]}}, lw[15:0]} :
                     f3_m == 3'b100 ? {24'd0, lw[7:0]} :
                     f3_m == 3'b101 ? {16'd0, lw[15:0]} : lw;
    assign res_m = ld_m ? ld : alu_m;

    reg valid_w;
    always @(posedge clk) begin
        if (rst) begin
            valid_w <= 1'b0;
            wen_w <= 1'b0;
        end else begin
            valid_w <= valid_m;
            wen_w <= wen_m;
            rd_w <= rd_m;
            res_w <= res_m;
        end
    end

    // ---------------------------------------------------------------- WB
    always @(posedge clk) if (wen_w) rf[rd_w] <= res_w;
    assign retire = valid_w;
endmodule
