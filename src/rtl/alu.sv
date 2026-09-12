module alu (
    input logic [31:0] src_a,
    input logic [31:0] src_b,
    input logic [4:0] alu_ctrl,
    output logic [31:0] alu_result,
    output logic zero
);
    // Base RV32I only. RV32M (MUL/DIV) is iterative in muldiv_unit.sv on the stall path,
    // not combinational here (B3: the combinational multiply/divide was the critical path).
    always_comb begin
        case (alu_ctrl)
            5'b00000: alu_result = src_a + src_b;                                        // ADD
            5'b00001: alu_result = src_a - src_b;                                        // SUB
            5'b00010: alu_result = src_a & src_b;                                        // AND
            5'b00011: alu_result = src_a | src_b;                                        // OR
            5'b00100: alu_result = src_a ^ src_b;                                        // XOR
            5'b00101: alu_result = src_a << src_b[4:0];                                  // SLL
            5'b00110: alu_result = src_a >> src_b[4:0];                                  // SRL
            5'b00111: alu_result = $signed(src_a) >>> src_b[4:0];                        // SRA
            5'b01000: alu_result = ($signed(src_a) < $signed(src_b)) ? 32'd1 : 32'd0;   // SLT
            5'b01001: alu_result = (src_a < src_b) ? 32'd1 : 32'd0;                     // SLTU
            default:  alu_result = 32'h0;
        endcase
        zero = (alu_result == 32'h0);
    end
endmodule
