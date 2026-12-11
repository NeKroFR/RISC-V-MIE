// Zca decompressor (RV32), in front of decode: `raw` is the 32 bits at pc; a 32-bit
// instruction (low bits 11) passes through, a 16-bit one (raw[15:0]) becomes its 32-bit
// equivalent. Only Zca: the floating-point loads/stores (c.flw/c.fsw/c.fld/c.fsd and the sp
// forms) are illegal, as are 0x0000, the reserved encodings and RV32's shamt[5] = 1 shifts:
// `illegal` says so (the core traps them as illegal instructions, cause 2) and x is then a
// don't-care -- some harmless ALU/load/store/jump form, never a CSR, PAC, MUL/DIV, AMO or GXF
// op. HINTs (rd = x0, shamt 0, c.nop with an immediate) are legal and expand to their no-op
// 32-bit forms.
module rvc_expand (
    input  logic [31:0] raw,
    output logic [31:0] x,
    output logic illegal
);
    logic [15:0] c;
    assign c = raw[15:0];
    localparam logic [6:0] OP_IMM = 7'b0010011, OP = 7'b0110011, LOAD = 7'b0000011,
                           STORE = 7'b0100011, LUI = 7'b0110111, JAL = 7'b1101111,
                           JALR = 7'b1100111, BRANCH = 7'b1100011;

    logic [4:0]  rd, rs2, rdp, rs1p, rs2p;
    logic [11:0] imm6;           // sign-extended {c[12], c[6:2]}
    logic [11:0] lw_off, lwsp_off, swsp_off, a4spn;
    logic [11:0] a16sp;
    logic [20:0] j_off;
    logic [12:0] b_off;
    logic [5:0]  shamt;
    assign rd    = c[11:7];
    assign rs2   = c[6:2];
    assign rdp   = {2'b01, c[4:2]};
    assign rs1p  = {2'b01, c[9:7]};
    assign rs2p  = {2'b01, c[4:2]};
    assign imm6  = {{7{c[12]}}, c[6:2]};
    assign shamt = {c[12], c[6:2]};
    assign lw_off   = {5'b0, c[5], c[12:10], c[6], 2'b00};
    assign lwsp_off = {4'b0, c[3:2], c[12], c[6:4], 2'b00};
    assign swsp_off = {4'b0, c[8:7], c[12:9], 2'b00};
    assign a4spn    = {2'b0, c[10:7], c[12:11], c[5], c[6], 2'b00};
    assign a16sp    = {{3{c[12]}}, c[4:3], c[5], c[2], c[6], 4'b0};
    assign j_off    = {{10{c[12]}}, c[8], c[10:9], c[6], c[7], c[2], c[11], c[5:3], 1'b0};
    assign b_off    = {{5{c[12]}}, c[6:5], c[2], c[11:10], c[4:3], 1'b0};

    function automatic logic [31:0] i_type(input logic [11:0] imm, input logic [4:0] rs1,
                                           input logic [2:0] f3, input logic [4:0] rdx,
                                           input logic [6:0] op);
        i_type = {imm, rs1, f3, rdx, op};
    endfunction
    function automatic logic [31:0] r_type(input logic [6:0] f7, input logic [4:0] rs2x,
                                           input logic [4:0] rs1, input logic [2:0] f3,
                                           input logic [4:0] rdx);
        r_type = {f7, rs2x, rs1, f3, rdx, OP};
    endfunction
    function automatic logic [31:0] s_type(input logic [11:0] imm, input logic [4:0] rs2x,
                                           input logic [4:0] rs1);
        s_type = {imm[11:5], rs2x, rs1, 3'b010, imm[4:0], STORE};
    endfunction
    function automatic logic [31:0] jal_to(input logic [4:0] rdx);
        jal_to = {j_off[20], j_off[10:1], j_off[11], j_off[19:12], rdx, JAL};
    endfunction
    function automatic logic [31:0] b_type(input logic [2:0] f3);
        b_type = {b_off[12], b_off[10:5], 5'd0, rs1p, f3, b_off[4:1], b_off[11], BRANCH};
    endfunction

    always_comb begin
        x = raw;
        if (c[1:0] != 2'b11) case ({c[1:0], c[15:13]})
            // ---- quadrant 0 ----
            5'b00_000: x = i_type(a4spn, 5'd2, 3'b000, rdp, OP_IMM); // c.addi4spn
            5'b00_010: x = i_type(lw_off, rs1p, 3'b010, rdp, LOAD);                       // c.lw
            5'b00_110: x = s_type(lw_off, rs2p, rs1p);                                     // c.sw
            // ---- quadrant 1 ----
            5'b01_000: x = i_type(imm6, rd, 3'b000, rd, OP_IMM);                          // c.addi / c.nop
            5'b01_001: x = jal_to(5'd1);                                                   // c.jal
            5'b01_010: x = i_type(imm6, 5'd0, 3'b000, rd, OP_IMM);                        // c.li
            5'b01_011:
                if (rd == 5'd2) x = i_type(a16sp, 5'd2, 3'b000, 5'd2, OP_IMM);           // c.addi16sp
                else x = {{15{c[12]}}, c[6:2], rd, LUI};                                   // c.lui
            5'b01_100: case (c[11:10])
                2'b00: x = i_type({7'b0000000, c[6:2]}, rs1p, 3'b101, rs1p, OP_IMM); // c.srli
                2'b01: x = i_type({7'b0100000, c[6:2]}, rs1p, 3'b101, rs1p, OP_IMM); // c.srai
                2'b10: x = i_type(imm6, rs1p, 3'b111, rs1p, OP_IMM);                       // c.andi
                default: case (c[6:5])
                    2'b00:   x = r_type(7'b0100000, rs2p, rs1p, 3'b000, rs1p);             // c.sub
                    2'b01:   x = r_type(7'b0000000, rs2p, rs1p, 3'b100, rs1p);             // c.xor
                    2'b10:   x = r_type(7'b0000000, rs2p, rs1p, 3'b110, rs1p);             // c.or
                    default: x = r_type(7'b0000000, rs2p, rs1p, 3'b111, rs1p);             // c.and
                endcase
            endcase
            5'b01_101: x = jal_to(5'd0);                                                   // c.j
            5'b01_110: x = b_type(3'b000);                                                 // c.beqz
            5'b01_111: x = b_type(3'b001);                                                 // c.bnez
            // ---- quadrant 2 ----
            5'b10_000: x = i_type({7'b0, c[6:2]}, rd, 3'b001, rd, OP_IMM);     // c.slli
            5'b10_010: x = i_type(lwsp_off, 5'd2, 3'b010, rd, LOAD);       // c.lwsp
            5'b10_100:
                if (!c[12]) begin
                    if (rs2 == 5'd0) x = i_type(12'b0, rd, 3'b000, 5'd0, JALR); // c.jr
                    else x = r_type(7'b0, rs2, 5'd0, 3'b000, rd);                          // c.mv
                end else begin
                    if (rs2 == 5'd0) begin
                        if (rd == 5'd0) x = 32'h0010_0073;                                 // c.ebreak
                        else x = i_type(12'b0, rd, 3'b000, 5'd1, JALR);                    // c.jalr
                    end else x = r_type(7'b0, rs2, rd, 3'b000, rd);                        // c.add
                end
            5'b10_110: x = s_type(swsp_off, rs2, 5'd2);                                    // c.swsp
            default: x = 32'h0;   // c.fld/c.flw/c.fsd/c.fsw (+sp forms), quadrant 0 funct3 100: illegal
        endcase
    end
    // Reserved / not Zca: decoded as illegal (cause 2) via this flag, not by zeroing x (that
    // put wide zero-detects in front of every output bit).
    always_comb begin
        case ({c[1:0], c[15:13]})
            5'b00_000: illegal = a4spn == 12'b0;
            5'b00_010, 5'b00_110, 5'b01_000, 5'b01_001, 5'b01_010, 5'b01_101, 5'b01_110,
            5'b01_111, 5'b10_110: illegal = 1'b0;
            5'b01_011: illegal = (rd == 5'd2) ? (a16sp == 12'b0) : (shamt == 6'b0);
            5'b01_100: illegal = c[12] & (c[11:10] != 2'b10);
            5'b10_000: illegal = c[12];
            5'b10_010: illegal = rd == 5'd0;
            5'b10_100: illegal = ~c[12] & (rs2 == 5'd0) & (rd == 5'd0);
            default:   illegal = c[1:0] != 2'b11;
        endcase
    end
endmodule
