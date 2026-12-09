// muldiv_unit -- iterative RV32M multiply/divide (B3 timing fix).
//
// The M-extension used to be a single-cycle combinational block in alu.sv, whose 32x32
// multiply / 32-step divide was the core's critical path by ~20x (`make synth`: alu 1060
// gate levels vs the security stack's ~27-49). This moves it onto the existing pipeline
// stall, the same way QARMA-64 already does for PAC: a `start` pulse latches the operands,
// `busy` freezes the pipeline, and `valid` pulses for one cycle when the result is ready.
// Divide: 32 restoring-division steps, two per cycle (perf C4: one radix-4 step with parallel
// 1x/2x/3x trial subtracts), 16 iterations: 18 cycles including the latch and result cycles.
// Multiply: 32 shift-add steps with the high half kept in CARRY-SAVE form (perf C10), so a
// step is one 3:2 compressor with no carry propagation; 8 steps per cycle, 4 iterations:
// 6 cycles. The one real add (hi = sum + carry) happens once, in the result cycle.
// Latency depends only on the opcode (public), never on operand values -- including
// div-by-zero and overflow: no early termination, so no operand-dependent timing channel.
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

    localparam int DIV_ITER  = 16;  // radix-4 division iterations (2 quotient bits each)
    localparam int MUL_STEPS = 8;   // carry-save multiply steps per iteration
    localparam int MUL_ITER  = 32 / MUL_STEPS;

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

    // Multiply: {hi, lo} product register with hi in carry-save form (hi = hi_s + hi_c). lo
    // starts as the multiplier and shifts right as product bits arrive at its top.
    logic [31:0] hi_s, hi_c, prod_lo, mcand;
    logic [31:0] quot, divisor_r; // divide: quotient / divisor magnitude
    logic [33:0] divisor3_r;      // divide: 3 * divisor magnitude, for the radix-4 digit select
    logic [31:0] rem;           // divide: partial remainder

    // One radix-4 restoring-division step (two quotient bits): shift the next two dividend
    // bits into the partial remainder (r4 = 4*rem + 2 bits < 4*divisor, since rem < divisor),
    // trial-subtract 1x, 2x and 3x the divisor IN PARALLEL, and take the largest multiple that
    // fits as the quotient digit. Same quotient/remainder as two radix-2 restoring steps
    // (restoring division is unique), but one subtract deep instead of two chained ones,
    // whose first sign bit would gate the second. Returns {rem', quot'}.
    function automatic [63:0] div_step4(input [31:0] r, input [31:0] q, input [31:0] d,
                                        input [33:0] d3);
        logic [33:0] r4;
        logic [34:0] t1, t2, t3;
        r4 = {r, q[31:30]};
        t1 = {1'b0, r4} - {3'b0, d};
        t2 = {1'b0, r4} - {2'b0, d, 1'b0};
        t3 = {1'b0, r4} - {1'b0, d3};
        if      (~t3[34]) div_step4 = {t3[31:0], q[29:0], 2'd3};
        else if (~t2[34]) div_step4 = {t2[31:0], q[29:0], 2'd2};
        else if (~t1[34]) div_step4 = {t1[31:0], q[29:0], 2'd1};
        else              div_step4 = {r4[31:0], q[29:0], 2'd0};
    endfunction

    // One carry-save shift-add multiply step. pp = the multiplicand if the current multiplier
    // bit (lo[0]) is set; a 3:2 compressor gives s2 + 2*c2 = s + c + pp exactly. Bit 0 of the
    // window is then final -- s2[0] (c2 only has weight >= 2) -- so it shifts into the top of
    // lo, and the window moves right by one: s' = s2 >> 1, c' = c2. Invariant: s + c is the
    // true high half (< 2^32, so neither word overflows). Returns {s', c', lo'}.
    function automatic [95:0] mul_csa_step(input [31:0] s, input [31:0] c, input [31:0] lo,
                                           input [31:0] mc);
        logic [31:0] pp, s2, c2;
        pp = lo[0] ? mc : 32'b0;
        s2 = s ^ c ^ pp;
        c2 = (s & c) | (s & pp) | (c & pp);
        mul_csa_step = {1'b0, s2[31:1], c2, s2[0], lo[31:1]};
    endfunction

    // Per cycle: one radix-4 divide step, or MUL_STEPS chained carry-save multiply steps
    // (each only 3:2-compressor deep, since no carry propagates).
    logic [63:0] div_2;
    logic [95:0] mul_n;
    assign div_2 = div_step4(rem, quot, divisor_r, divisor3_r);
    always_comb begin
        mul_n = {hi_s, hi_c, prod_lo};
        for (int k = 0; k < MUL_STEPS; k++)
            mul_n = mul_csa_step(mul_n[95:64], mul_n[63:32], mul_n[31:0], mcand);
    end

    logic [5:0] last_iter;   // the iteration count for the latched op (opcode-only)
    assign last_iter = is_div_r ? DIV_ITER[5:0] : MUL_ITER[5:0];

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
            hi_s          <= 32'b0;
            hi_c          <= 32'b0;
            prod_lo       <= mag_b;                   // multiplier magnitude
            mcand         <= mag_a;
            rem           <= 32'b0;
            quot          <= mag_a;                   // dividend magnitude
            divisor_r     <= mag_b;
            divisor3_r    <= {2'b0, mag_b} + {1'b0, mag_b, 1'b0};
        end else if (running) begin
            if (counter == last_iter) begin
                running <= 1'b0;
                counter <= 6'd0;
            end else begin
                counter <= counter + 6'd1;
                if (is_div_r) begin
                    rem  <= div_2[63:32];
                    quot <= div_2[31:0];
                end else begin
                    hi_s    <= mul_n[95:64];
                    hi_c    <= mul_n[63:32];
                    prod_lo <= mul_n[31:0];
                end
            end
        end
    end

    // --- Result (combinational on the valid cycle) -----------------------------------
    logic [63:0] prod_full;
    logic [31:0] prod_hi, mul_res, q_signed, r_signed, div_res, normal;
    assign prod_hi   = hi_s + hi_c;   // resolve the carry-save high half (the only real add)
    assign prod_full = prod_neg_r ? -{prod_hi, prod_lo} : {prod_hi, prod_lo};
    assign mul_res   = hi_r ? prod_full[63:32] : prod_full[31:0];
    assign q_signed  = neg_q_r ? -quot : quot;
    assign r_signed  = neg_r_r ? -rem  : rem;
    assign div_res   = op1_r ? r_signed : q_signed;
    assign normal    = is_div_r ? div_res : mul_res;

    assign valid  = running & (counter == last_iter);
    assign busy   = running;
    assign result = valid ? (special_r ? special_val_r : normal) : 32'b0;

    // SVA: valid and busy are one-shot handshake states; a result is produced exactly once.
    assert property (@(posedge clk) disable iff (reset) valid |-> busy);
    assert property (@(posedge clk) disable iff (reset) $rose(running) |-> $past(start));

    // SVA: constant time. A shadow counter, independent of counter/last_iter, measures each
    // operation from its start cycle to its valid cycle (inclusive). It must equal the
    // documented per-opcode latency, MUL* 6 and DIV*/REM* 18, for every operand, so any early
    // termination or operand-dependent path added later trips this, not just the tests.
    localparam int LAT_MUL = 6, LAT_DIV = 18;
    logic [5:0] lat_cycles;   // cycles since the start cycle (1 on the first busy cycle)
    logic       lat_div;      // op class from the opcode bits at start
    always_ff @(posedge clk) begin
        if (reset)                 lat_cycles <= 6'd0;
        else if (start & ~running) begin
            lat_cycles <= 6'd1;
            lat_div    <= op[2];
        end else if (running)      lat_cycles <= lat_cycles + 6'd1;
    end
    assert property (@(posedge clk) disable iff (reset)
        running |-> (valid == ({26'b0, lat_cycles} + 1 == (lat_div ? LAT_DIV : LAT_MUL))));

endmodule
