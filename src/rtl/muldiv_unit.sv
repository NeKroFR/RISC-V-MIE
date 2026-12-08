// muldiv_unit -- iterative RV32M multiply/divide (B3 timing fix).
//
// The M-extension used to be a single-cycle combinational block in alu.sv, whose 32x32
// multiply / 32-step divide was the core's critical path by ~20x (`make synth`: alu 1060
// gate levels vs the security stack's ~27-49). This moves it onto the existing pipeline
// stall, the same way QARMA-64 already does for PAC: a `start` pulse latches the operands,
// `busy` freezes the pipeline, and `valid` pulses for one cycle when the result is ready.
// 32 shift-add / restoring-division steps, run TWO per cycle (perf C4: radix-4 by chaining
// the radix-2 step), so 16 iterations: 18 cycles per M-op including the latch and result
// cycles (was 34). Latency is the same for every operand value, including div-by-zero and
// overflow -- no early termination, so no operand-dependent timing side channel.
//
// funct3 op map: 000 MUL, 001 MULH, 010 MULHSU, 011 MULHU,
//                100 DIV, 101 DIVU, 110 REM,    111 REMU.
module muldiv_unit (
    input  logic        clk,
    input  logic        reset,
    input  logic        start,      // is_muldiv & ~busy
    input  logic [2:0]  op,         // funct3
    input  logic [31:0] a,          // rs1
    input  logic [31:0] b,          // rs2
    output logic [31:0] result,
    output logic        valid,      // 1 cycle when result is ready
    output logic        busy
);

    localparam int ITER = 16;   // iterations of two radix-2 steps each (32 steps total)

    // --- Operand analysis (combinational, valid on the start cycle) -------------------
    logic is_div, signed_div;
    assign is_div     = op[2];              // 100..111 are the divide family
    assign signed_div = op[2] & ~op[0];     // DIV (100) / REM (110) are signed

    // Per-op signedness of each multiply operand (MUL takes the low word, so its sign is
    // irrelevant and treated as unsigned).
    logic mul_a_signed, mul_b_signed;
    assign mul_a_signed = (op == 3'b001) | (op == 3'b010); // MULH, MULHSU
    assign mul_b_signed = (op == 3'b001);                  // MULH

    logic a_neg_in, b_neg_in;
    assign a_neg_in = is_div ? (signed_div & a[31]) : (mul_a_signed & a[31]);
    assign b_neg_in = is_div ? (signed_div & b[31]) : (mul_b_signed & b[31]);

    logic [31:0] mag_a, mag_b;
    assign mag_a = a_neg_in ? -a : a;   // magnitude (two's complement negate)
    assign mag_b = b_neg_in ? -b : b;

    // Divide special cases (RISC-V spec): iterating with a zero divisor is meaningless, so
    // resolve them at latch time and bypass the loop's result.
    logic div_by_zero, div_overflow, special;
    logic [31:0] special_val;
    assign div_by_zero  = is_div & (b == 32'b0);
    assign div_overflow = signed_div & (a == 32'h8000_0000) & (b == 32'hFFFF_FFFF);
    assign special      = div_by_zero | div_overflow;
    always_comb begin
        if (div_by_zero)       special_val = op[1] ? a : 32'hFFFF_FFFF; // REM/REMU->a, DIV/DIVU->-1
        else /* div_overflow */special_val = op[1] ? 32'b0 : 32'h8000_0000; // REM->0, DIV->INT_MIN
    end

    // --- Sequential state ------------------------------------------------------------
    logic [5:0]  counter;
    logic        running;
    logic        is_div_r, hi_r, op1_r, prod_neg_r, neg_q_r, neg_r_r, special_r;
    logic [31:0] special_val_r;

    logic [63:0] acc, mcand;    // multiply: accumulator + shifting multiplicand
    logic [31:0] mplier;        // multiply: shifting multiplier
    logic [31:0] quot, divisor_r; // divide: quotient / divisor magnitude
    logic [31:0] rem;           // divide: partial remainder

    // One restoring-division step: shift the next dividend bit into the partial remainder,
    // trial-subtract the divisor, keep the difference and set the quotient bit if it fits.
    // Returns {rem', quot'}.
    function automatic [63:0] div_step(input [31:0] r, input [31:0] q, input [31:0] d);
        logic [32:0] r_sh, df;
        r_sh = {r, q[31]};
        df   = r_sh - {1'b0, d};
        if (~df[32]) div_step = {df[31:0],   q[30:0], 1'b1};   // rem_sh >= divisor
        else         div_step = {r_sh[31:0], q[30:0], 1'b0};
    endfunction

    // One shift-add multiply step. Returns {acc', mcand', mplier'}.
    function automatic [159:0] mul_step(input [63:0] ac, input [63:0] mc, input [31:0] mp);
        mul_step = {(mp[0] ? ac + mc : ac), mc << 1, {1'b0, mp[31:1]}};
    endfunction

    // Two steps per cycle, chained combinationally.
    logic [63:0]  div_1, div_2;
    logic [159:0] mul_1, mul_2;
    assign div_1 = div_step(rem, quot, divisor_r);
    assign div_2 = div_step(div_1[63:32], div_1[31:0], divisor_r);
    assign mul_1 = mul_step(acc, mcand, mplier);
    assign mul_2 = mul_step(mul_1[159:96], mul_1[95:32], mul_1[31:0]);

    always_ff @(posedge clk) begin
        if (reset) begin
            running <= 1'b0;
            counter <= 6'd0;
        end else if (start & ~running) begin
            running       <= 1'b1;
            counter       <= 6'd0;
            is_div_r      <= is_div;
            hi_r          <= (op[1:0] != 2'b00);      // multiply: take the high word unless MUL
            op1_r         <= op[1];                   // divide: 1 => REM/REMU (remainder)
            prod_neg_r    <= a_neg_in ^ b_neg_in;
            neg_q_r       <= a_neg_in ^ b_neg_in;     // quotient sign
            neg_r_r       <= a_neg_in;                // remainder takes the dividend's sign
            special_r     <= special;
            special_val_r <= special_val;
            acc           <= 64'b0;
            mcand         <= {32'b0, mag_a};
            mplier        <= mag_b;
            rem           <= 32'b0;
            quot          <= mag_a;                   // dividend magnitude
            divisor_r     <= mag_b;
        end else if (running) begin
            if (counter == ITER[5:0]) begin
                running <= 1'b0;
                counter <= 6'd0;
            end else begin
                counter <= counter + 6'd1;
                if (is_div_r) begin
                    rem  <= div_2[63:32];
                    quot <= div_2[31:0];
                end else begin
                    acc    <= mul_2[159:96];
                    mcand  <= mul_2[95:32];
                    mplier <= mul_2[31:0];
                end
            end
        end
    end

    // --- Result (combinational on the valid cycle) -----------------------------------
    logic [63:0] prod_full;
    logic [31:0] mul_res, q_signed, r_signed, div_res, normal;
    assign prod_full = prod_neg_r ? -acc : acc;
    assign mul_res   = hi_r ? prod_full[63:32] : prod_full[31:0];
    assign q_signed  = neg_q_r ? -quot : quot;
    assign r_signed  = neg_r_r ? -rem  : rem;
    assign div_res   = op1_r ? r_signed : q_signed;
    assign normal    = is_div_r ? div_res : mul_res;

    assign valid  = running & (counter == ITER[5:0]);
    assign busy   = running;
    assign result = valid ? (special_r ? special_val_r : normal) : 32'b0;

    // SVA: valid and busy are one-shot handshake states; a result is produced exactly once.
    assert property (@(posedge clk) disable iff (reset) valid |-> busy);
    assert property (@(posedge clk) disable iff (reset) $rose(running) |-> $past(start));

endmodule
