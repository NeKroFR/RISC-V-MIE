// Bit manipulation: Zba, Zbb, Zbs (RV32). One cycle, combinational. The controller decides
// which encodings are legal (per sub-extension parameter) and routes the result here
// (result_src 1011); this unit only decodes which op from the instruction bits, so an
// illegal encoding's value here is a don't-care (it never reaches a register).
//
// a = rs1; b = rs2 (OP) or the immediate (OP-IMM: shamt / bit index in b[4:0]).
// clz/ctz/cpop are log-depth trees, not priority chains: they sit on the regfile -> regfile
// path next to the ALU.
module bitmanip_unit (
    input  logic [31:0] a,
    input  logic [31:0] b,
    input  logic [31:0] instr,
    output logic [31:0] result
);
    logic [2:0] f3;
    logic [6:0] f7;
    logic [4:0] f5u;     // the rs2 field: selects the unary ops
    logic       imm;     // OP-IMM (opcode bit 5 clear) rather than OP
    assign f3  = instr[14:12];
    assign f7  = instr[31:25];
    assign f5u = instr[24:20];
    assign imm = ~instr[5];

    // Leading zeros: a tree over 2-bit groups. Each node: z = both halves zero, count =
    // left zero ? {1, right count} : {0, left count} (no adders). 32 for a = 0.
    function automatic logic [5:0] clz32(input logic [31:0] x);
        logic [15:0] z1, c1;
        logic [7:0]  z2;
        logic [15:0] c2;
        logic [3:0]  z3;
        logic [11:0] c3;
        logic [1:0]  z4;
        logic [7:0]  c4;
        for (int k = 0; k < 16; k++) begin
            z1[k] = ~x[2*k+1] & ~x[2*k];
            c1[k] = ~x[2*k+1];
        end
        for (int k = 0; k < 8; k++) begin
            z2[k]         = z1[2*k+1] & z1[2*k];
            c2[2*k +: 2]  = z1[2*k+1] ? {1'b1, c1[2*k]} : {1'b0, c1[2*k+1]};
        end
        for (int k = 0; k < 4; k++) begin
            z3[k]         = z2[2*k+1] & z2[2*k];
            c3[3*k +: 3]  = z2[2*k+1] ? {1'b1, c2[2*(2*k) +: 2]} : {1'b0, c2[2*(2*k+1) +: 2]};
        end
        for (int k = 0; k < 2; k++) begin
            z4[k]         = z3[2*k+1] & z3[2*k];
            c4[4*k +: 4]  = z3[2*k+1] ? {1'b1, c3[3*(2*k) +: 3]} : {1'b0, c3[3*(2*k+1) +: 3]};
        end
        if (z4[1] & z4[0]) clz32 = 6'd32;
        else               clz32 = z4[1] ? {2'b01, c4[3:0]} : {2'b00, c4[7:4]};
    endfunction

    function automatic logic [31:0] rev32(input logic [31:0] x);
        for (int k = 0; k < 32; k++) rev32[k] = x[31 - k];
    endfunction

    // Population count: an adder tree (pairs, then 2-, 3-, 4-, 5-bit sums).
    function automatic logic [5:0] cpop32(input logic [31:0] x);
        logic [31:0] s1;   // 16 x 2 bits
        logic [23:0] s2;   //  8 x 3 bits
        logic [15:0] s3;   //  4 x 4 bits
        logic [9:0]  s4;   //  2 x 5 bits
        for (int k = 0; k < 16; k++) s1[2*k +: 2] = {1'b0, x[2*k]} + {1'b0, x[2*k+1]};
        for (int k = 0; k < 8; k++)  s2[3*k +: 3] = {1'b0, s1[4*k +: 2]} + {1'b0, s1[4*k+2 +: 2]};
        for (int k = 0; k < 4; k++)  s3[4*k +: 4] = {1'b0, s2[6*k +: 3]} + {1'b0, s2[6*k+3 +: 3]};
        for (int k = 0; k < 2; k++)  s4[5*k +: 5] = {1'b0, s3[8*k +: 4]} + {1'b0, s3[8*k+4 +: 4]};
        cpop32 = {1'b0, s4[4:0]} + {1'b0, s4[9:5]};
    endfunction

    logic [31:0] onehot;     // 1 << b[4:0] (Zbs)
    logic [31:0] rol_v, ror_v;
    logic        lt, ltu;
    assign onehot = 32'd1 << b[4:0];
    assign rol_v  = (a << b[4:0]) | (a >> (6'd32 - {1'b0, b[4:0]}));
    assign ror_v  = (a >> b[4:0]) | (a << (6'd32 - {1'b0, b[4:0]}));
    assign lt     = $signed(a) < $signed(b);
    assign ltu    = a < b;

    always_comb begin
        result = 32'b0;
        case (f7)
            7'b0010000: result = (a << f3[2:1]) + b;                     // sh1add/sh2add/sh3add
            7'b0100000: case (f3)
                3'b111:  result = a & ~b;                                // andn
                3'b110:  result = a | ~b;                                // orn
                default: result = ~(a ^ b);                              // xnor
            endcase
            7'b0000101: case (f3)
                3'b100:  result = lt  ? a : b;                           // min
                3'b101:  result = ltu ? a : b;                           // minu
                3'b110:  result = lt  ? b : a;                           // max
                default: result = ltu ? b : a;                           // maxu
            endcase
            7'b0000100: result = {16'b0, a[15:0]};                       // zext.h
            7'b0110000:
                if (f3 == 3'b101) result = ror_v;                        // ror / rori
                else if (!imm)    result = rol_v;                        // rol
                else case (f5u)                                          // unary (OP-IMM, f3 001)
                    5'b00000: result = {26'b0, clz32(a)};                // clz
                    5'b00001: result = {26'b0, clz32(rev32(a))};         // ctz
                    5'b00010: result = {26'b0, cpop32(a)};               // cpop
                    5'b00100: result = {{24{a[7]}}, a[7:0]};             // sext.b
                    default:  result = {{16{a[15]}}, a[15:0]};           // sext.h
                endcase
            7'b0010100:
                if (f3 == 3'b101)                                        // orc.b
                    result = {{8{|a[31:24]}}, {8{|a[23:16]}}, {8{|a[15:8]}}, {8{|a[7:0]}}};
                else result = a | onehot;                                // bset / bseti
            7'b0110100:
                if (f3 == 3'b101) result = {a[7:0], a[15:8], a[23:16], a[31:24]}; // rev8
                else result = a ^ onehot;                                // binv / binvi
            7'b0100100:
                if (f3 == 3'b101) result = {31'b0, |(a & onehot)};       // bext / bexti
                else result = a & ~onehot;                               // bclr / bclri
            default: ;
        endcase
    end
endmodule
