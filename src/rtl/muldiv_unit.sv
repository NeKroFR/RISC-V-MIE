// muldiv_unit -- iterative RV32M multiply/divide (B3 timing fix).
//
// The M-extension used to be a single-cycle combinational block in alu.sv, whose 32x32
// multiply / 32-step divide was the core's critical path by ~20x (`make synth`: alu 1060
// gate levels vs the security stack's ~27-49). This moves it onto the existing pipeline
// stall, the same way QARMA-64 already does for PAC: a `start` pulse latches the operands,
// `busy` freezes the pipeline, and `valid` pulses for one cycle when the result is ready.
// Divide: 32 restoring-division steps, four per cycle (perf C15: one radix-16 step with all 15
// trial subtracts 1x..15x in parallel; C4 was radix-4), 8 iterations: 10 cycles including the
// latch and result cycles.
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

    localparam int DIV_ITER  = 8;   // radix-16 division iterations (4 quotient bits each)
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
    // divide: the odd multiples k * divisor (k = 3..15) for the radix-16 digit select, latched
    // at start; the even ones are shifts of these (2d = d<<1, 6d = 3d<<1, 12d = 3d<<2, ...).
    logic [33:0] d3_r;
    logic [34:0] d5_r, d7_r;
    logic [35:0] d9_r, d11_r, d13_r, d15_r;
    logic [31:0] rem;           // divide: partial remainder

    // One radix-16 restoring-division step (four quotient bits): shift the next four dividend
    // bits into the partial remainder (r16 = 16*rem + 4 bits < 16*divisor, since rem < divisor),
    // trial-subtract every multiple 1x..15x of the divisor IN PARALLEL, and take the largest
    // that fits as the quotient digit. Same quotient/remainder as four radix-2 restoring steps
    // (restoring division is unique), but one subtract deep instead of four chained ones.
    // ge[k] = (r16 >= k*d) is monotone in k (a thermometer code), so the digit is the last k
    // with ge[k] set: sel[k] = ge[k] & ~ge[k+1] is one-hot.
    // dmul[k] = k * divisor, 36 bits each (15 * (2^32-1) < 2^36), as a flat vector: entry k is
    // dmul[36*k +: 36] (a packed 2-D array would be tidier, but older yosys can't parse one).
    logic [16*36-1:0] dmul;
    assign dmul[36*0 +: 36] = 36'b0;
    assign dmul[36*1 +: 36] = {4'b0, divisor_r};
    assign dmul[36*2 +: 36] = {3'b0, divisor_r, 1'b0};
    assign dmul[36*3 +: 36] = {2'b0, d3_r};
    assign dmul[36*4 +: 36] = {2'b0, divisor_r, 2'b0};
    assign dmul[36*5 +: 36] = {1'b0, d5_r};
    assign dmul[36*6 +: 36] = {1'b0, d3_r, 1'b0};
    assign dmul[36*7 +: 36] = {1'b0, d7_r};
    assign dmul[36*8 +: 36] = {1'b0, divisor_r, 3'b0};
    assign dmul[36*9 +: 36] = d9_r;
    assign dmul[36*10 +: 36] = {d5_r, 1'b0};
    assign dmul[36*11 +: 36] = d11_r;
    assign dmul[36*12 +: 36] = {d3_r, 2'b0};
    assign dmul[36*13 +: 36] = d13_r;
    assign dmul[36*14 +: 36] = {d7_r, 1'b0};
    assign dmul[36*15 +: 36] = d15_r;

    logic [35:0] r16;
    logic [16:0] div_ge;     // div_ge[k] = r16 >= k*d; [0] = 1, [16] = 0 (sentinels)
    logic [15:0] div_sel;    // one-hot: the digit
    logic [35:0] div_m;      // the selected multiple, digit * d
    logic [31:0] div_rem_n;  // r16 - digit * d  (< d)
    logic [3:0]  div_digit;
    assign r16 = {rem, quot[31:28]};
    // 15 magnitude compares (carry-out only: far cheaper than 15 full subtracts), then ONE
    // subtract of the selected multiple. The one-hot select is an AND-OR with balanced
    // OR-reductions (an if-chain over k would map to 16 muxes in series).
    always_comb begin
        logic [15:0] col;
        div_ge[0]  = 1'b1;
        div_ge[16] = 1'b0;
        for (int k = 1; k < 16; k++) div_ge[k] = (r16 >= dmul[36*k +: 36]);
        for (int k = 0; k < 16; k++) div_sel[k] = div_ge[k] & ~div_ge[k+1];
        for (int j = 0; j < 36; j++) begin
            for (int k = 0; k < 16; k++) col[k] = dmul[36*k + j];
            div_m[j] = |(div_sel & col);
        end
        div_digit[0] = |(div_sel & 16'hAAAA);
        div_digit[1] = |(div_sel & 16'hCCCC);
        div_digit[2] = |(div_sel & 16'hF0F0);
        div_digit[3] = |(div_sel & 16'hFF00);
    end
    assign div_rem_n = r16[31:0] - div_m[31:0];   // exact: the true difference is < d < 2^32

    // 3-operand add via one carry-save level, for the latch-time multiples (not two chained adds).
    // The carry vector's top bit is dropped. It is always 0: no input has bit 35 set (in fact the
    // carries above bit 33 are all 0 for both uses, 11d and 13d).
    function automatic [35:0] add3(input [35:0] x, input [35:0] y, input [35:0] z);
        logic [35:0] mj;
        mj   = (x & y) | (x & z) | (y & z);
        add3 = (x ^ y ^ z) + {mj[34:0], 1'b0};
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

    // Per cycle: one radix-16 divide step, or MUL_STEPS chained carry-save multiply steps
    // (each only 3:2-compressor deep, since no carry propagates).
    logic [95:0] mul_n;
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
            d3_r          <= {2'b0, mag_b} + {1'b0, mag_b, 1'b0};
            d5_r          <= {3'b0, mag_b} + {1'b0, mag_b, 2'b0};
            d7_r          <= {mag_b, 3'b0} - {3'b0, mag_b};
            d9_r          <= {4'b0, mag_b} + {1'b0, mag_b, 3'b0};
            d11_r         <= add3({1'b0, mag_b, 3'b0}, {3'b0, mag_b, 1'b0}, {4'b0, mag_b});
            d13_r         <= add3({1'b0, mag_b, 3'b0}, {2'b0, mag_b, 2'b0}, {4'b0, mag_b});
            d15_r         <= {mag_b, 4'b0} - {4'b0, mag_b};
        end else if (running) begin
            if (counter == last_iter) begin
                running <= 1'b0;
                counter <= 6'd0;
            end else begin
                counter <= counter + 6'd1;
                if (is_div_r) begin
                    rem  <= div_rem_n;
                    quot <= {quot[27:0], div_digit};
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
    // documented per-opcode latency, MUL* 6 and DIV*/REM* 10, for every operand, so any early
    // termination or operand-dependent path added later trips this, not just the tests.
    localparam int LAT_MUL = 6, LAT_DIV = 10;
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
