// entropy_src: a SIMULATION MODEL of the SoC entropy source behind the Zkr seed CSR. Not a
// TRNG: the bits come from a fixed-seed xorshift32 stepped every clock, so they are
// reproducible. An integrator replaces this block with a physical noise source and its
// health tests (those are what hold BIST at start-up and report DEAD on a failure).
//
// States (es_opst): BIST (00) for BIST_CYCLES after reset, then ES16 (10). Each take (the core
// consumed the 16 bits) goes to WAIT (01) for WAIT_CYCLES, then back to ES16 with fresh bits.
// The model never reports DEAD (11). Every output is a flop.
module entropy_src #(
    parameter int BIST_CYCLES = 64,
    parameter int WAIT_CYCLES = 128
) (
    input  logic        clk,
    input  logic        reset,
    input  logic        take,
    output logic [1:0]  opst,
    output logic [15:0] entropy
);
    localparam logic [1:0] BIST = 2'b00, WAIT = 2'b01, ES16 = 2'b10;

    logic [31:0] x, x1, x2, x3;
    logic [7:0]  cnt;
    assign x1 = x  ^ (x  << 13);
    assign x2 = x1 ^ (x1 >> 17);
    assign x3 = x2 ^ (x2 << 5);
    assign entropy = x[31:16] ^ x[15:0];

    always_ff @(posedge clk) begin
        if (reset) begin
            x    <= 32'h2545_F491;
            opst <= BIST;
            cnt  <= 8'(BIST_CYCLES);
        end else begin
            x <= x3;
            case (opst)
                ES16: if (take) begin opst <= WAIT; cnt <= 8'(WAIT_CYCLES); end
                default: if (cnt == 8'd0) opst <= ES16; else cnt <= cnt - 8'd1;
            endcase
        end
    end
endmodule
