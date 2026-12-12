// muldiv_unit -- iterative RV32M multiply/divide (B3 timing fix).
//
// The M-extension used to be a single-cycle combinational block in alu.sv, whose 32x32
// multiply / 32-step divide was the core's critical path by ~20x (`make synth`: alu 1060
// gate levels vs the security stack's ~27-49). This moves it onto the existing pipeline
// stall, the same way QARMA-64 already does for PAC: a `start` pulse latches the operands,
// `busy` freezes the pipeline, and `valid` pulses for one cycle when the result is ready.
// Divide: 32 restoring-division steps, four per cycle (perf C15: one radix-16 step with all 15
// trial subtracts 1x..15x in parallel; C4 was radix-4). 9 cycles (perf C18; was 10): the start
// cycle also does the first digit (a 4-bit table lookup, since the remainder is 0 there), then 7
// iterations and the result cycle.
// Multiply: 2 cycles (perf C17; C16 made it 3, was 6). The start cycle forms all 33 signed
// partial products straight from rs1/rs2 (Baugh-Wooley, so no negate first) and reduces them
// with a Wallace tree of 3:2 compressors (8 levels, no carry propagation) to two 64-bit words,
// latched in carry-save form; the result cycle does the one 64-bit add. (Tree and add in one
// cycle came to 50 levels against the core's 40.)
// Latency depends only on the opcode (public), never on operand values -- including
// div-by-zero and overflow: no early termination, so no operand-dependent timing channel.
//
// funct3 op map: 000 MUL, 001 MULH, 010 MULHSU, 011 MULHU,
//                100 DIV, 101 DIVU, 110 REM,    111 REMU.
module muldiv_unit (
    input  logic        clk,
    input  logic        reset,
    input  logic        start,      // is_muldiv & ~busy
    input  logic        kill,       // the instruction's fetch faulted: don't run (start still
                                    // feeds operand isolation, which keeps it off the deep path)
    input  logic [2:0]  op,         // funct3
    input  logic [31:0] a,          // rs1
    input  logic [31:0] b,          // rs2
    output logic [31:0] result,
    output logic        valid,      // 1 cycle when result is ready
    output logic        busy
);

    localparam int DIV_ITER  = 7;   // radix-16 division iterations (4 quotient bits each)
    localparam int MUL_ITER  = 0;   // multiply: one tree cycle, then the result cycle

    // --- Operand analysis (combinational, valid on the start cycle) -------------------
    // Operand isolation: a and b only matter on the start cycle (everything built from them is
    // latched there), so they are gated by start. Between M-ext ops the multiply tree (~15k
    // cells) and the divide's adders then hold still instead of switching with every register
    // read, which would put rs1/rs2 on the power and EM trace of every instruction.
    logic [31:0] ia, ib;
    assign ia = a & {32{start}};
    assign ib = b & {32{start}};

    logic is_div, signed_div;
    assign is_div     = op[2];              // 100..111 are the divide family
    assign signed_div = op[2] & ~op[0];     // DIV (100) / REM (110) are signed

    // Per-op signedness of each multiply operand (MUL takes the low word, so its sign is
    // irrelevant and treated as unsigned).
    logic mul_a_signed, mul_b_signed;
    assign mul_a_signed = (op == 3'b001) | (op == 3'b010); // MULH, MULHSU
    assign mul_b_signed = (op == 3'b001);                  // MULH

    logic a_neg_in, b_neg_in;
    assign a_neg_in = signed_div & ia[31];   // divide only: the multiply's rows are signed
    assign b_neg_in = signed_div & ib[31];

    logic [27:0] mag_a;                 // |a| below the top nibble (that is div_na, below)
    logic [31:0] mag_b;
    assign mag_a = a_neg_in ? -ia[27:0] : ia[27:0];   // magnitude (two's complement negate)
    assign mag_b = b_neg_in ? -ib : ib;

    // Divide special cases (RISC-V spec): iterating with a zero divisor is meaningless, so
    // resolve them at latch time and bypass the loop's result.
    logic div_by_zero, div_overflow, special;
    logic [31:0] special_val;
    assign div_by_zero  = is_div & (ib == 32'b0);
    assign div_overflow = signed_div & (ia == 32'h8000_0000) & (ib == 32'hFFFF_FFFF);
    assign special      = div_by_zero | div_overflow;
    always_comb begin
        if (div_by_zero)       special_val = op[1] ? ia : 32'hFFFF_FFFF; // REM/REMU->a, DIV/DIVU->-1
        else /* div_overflow */special_val = op[1] ? 32'b0 : 32'h8000_0000; // REM->0, DIV->INT_MIN
    end

    // --- Sequential state ------------------------------------------------------------
    logic [5:0]  counter;
    logic        running;
    logic        is_div_r, hi_r, op1_r, neg_q_r, neg_r_r, special_r;
    logic [31:0] special_val_r;

    // Multiply: the product in carry-save form (prod = ms + mc mod 2^64), latched at start.
    logic [63:0] ms, mc;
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

    // The first digit, in the start cycle: the remainder is 0 there, so r16 is the top nibble of
    // |a| and the digit can only be nonzero for |b| < 16. Both come straight from a and b, not
    // through the 32-bit negates (-x = ~x + 1: the carry reaches bit 28 only if x[27:0] == 0).
    logic [3:0] div_na, div_nb, div_d0, div_r0;
    logic       div_bsmall;
    assign div_na     = a_neg_in ? (~ia[31:28] + {3'b0, ia[27:0] == 28'b0}) : ia[31:28];
    assign div_nb     = b_neg_in ? -ib[3:0] : ib[3:0];
    assign div_bsmall = b_neg_in ? (&ib[31:4] & |ib[3:0]) : (ib[31:4] == 28'b0);
    // {digit, remainder} of n / d for 4-bit n and d, as a 256-entry table indexed {n, d}: an
    // 8-input lookup is a shallow mux tree. (d = 0 is a divide by zero, whose result is the
    // special value anyway; its entry is {0, n}.)
    function automatic [2047:0] div4_table();
        logic [3:0] n4, d4;
        for (int n = 0; n < 16; n++)
            for (int d = 0; d < 16; d++) begin
                n4 = n[3:0];
                d4 = d[3:0];
                div4_table[8*(16*n + d) +: 8] = (d4 == 4'd0) ? {4'd0, n4} : {n4 / d4, n4 % d4};
            end
    endfunction
    localparam logic [2047:0] DIV4 = div4_table();
    logic [7:0] d0_ent;
    assign d0_ent = DIV4[8*{div_na, div_nb} +: 8];
    assign div_d0 = div_bsmall ? d0_ent[7:4] : 4'd0;
    assign div_r0 = div_bsmall ? d0_ent[3:0] : div_na;

    // 3-operand add via one carry-save level, for the latch-time multiples (not two chained adds).
    // The carry vector's top bit is dropped. It is always 0: no input has bit 35 set (in fact the
    // carries above bit 33 are all 0 for both uses, 11d and 13d).
    function automatic [35:0] add3(input [35:0] x, input [35:0] y, input [35:0] z);
        logic [35:0] mj;
        mj   = (x & y) | (x & z) | (y & z);
        add3 = (x ^ y ^ z) + {mj[34:0], 1'b0};
    endfunction

    // --- Multiply: Wallace tree over the 33 partial products -------------------------
    // Rows 0..31 are a * b[k] * 2^k plus one inverted sign bit, row 32 is the -2^32 weight of
    // b's sign, and row 0 also carries the constant 2^33 (Baugh-Wooley, see below). Each
    // level groups the operands in threes and replaces every group with a 3:2 compressor's sum
    // and (shifted) carry, which keeps the total exactly mod 2^64, all the product needs:
    // 33 -> 22 -> 15 -> 10 -> 7 -> 5 -> 4 -> 3 -> 2.
    // All levels live in one flat vector (older yosys can't parse packed 2-D arrays); level l
    // starts at operand index tree_off(l).
    localparam int NPP = 33, NLVL = 8;
    function automatic int tree_n(input int l);     // operands at level l
        int n;
        n = NPP;
        for (int i = 0; i < l; i++) n = (n / 3) * 2 + (n % 3);
        tree_n = n;
    endfunction
    function automatic int tree_off(input int l);   // first operand index of level l
        int n, o;
        n = NPP; o = 0;
        for (int i = 0; i < l; i++) begin o = o + n; n = (n / 3) * 2 + (n % 3); end
        tree_off = o;
    endfunction
    localparam int TREE_OPS = tree_off(NLVL) + 2;   // all levels, the final two words last

    logic [64*TREE_OPS-1:0] tv /*verilator split_var*/;  // split_var: levels only look loop-like
    // Signed partial products, modified Baugh-Wooley: a and b as 33-bit two's complement
    // (bit 32 = the sign if the op treats it as signed, else 0). A product bit that pairs a
    // sign bit with a plain bit has weight -2^i: it goes in inverted, and the constants this
    // leaves sum to 2^33 + 2^65 = 2^33 mod 2^64 (a free bit of row 0). The sign x sign term
    // lands at 2^64 and drops out.
    logic mul_as, mul_bs;
    assign mul_as = mul_a_signed & ia[31];
    assign mul_bs = mul_b_signed & ib[31];
    assign tv[64*32 +: 64] = {~(ia & {32{mul_bs}}), 32'b0};

    generate
        for (genvar k = 0; k < 32; k++) begin : g_pp
            assign tv[64*k +: 64] = {30'b0, k == 0, ~(mul_as & ib[k]), ia & {32{ib[k]}}} << k;
        end
        for (genvar l = 0; l < NLVL; l++) begin : g_lvl
            localparam int N = tree_n(l), O = tree_off(l), O2 = tree_off(l + 1);
            for (genvar g = 0; g < N / 3; g++) begin : g_csa
                wire [63:0] x = tv[64*(O + 3*g)     +: 64];
                wire [63:0] y = tv[64*(O + 3*g + 1) +: 64];
                wire [63:0] z = tv[64*(O + 3*g + 2) +: 64];
                assign tv[64*(O2 + 2*g)     +: 64] = x ^ y ^ z;
                assign tv[64*(O2 + 2*g + 1) +: 64] = ((x & y) | (x & z) | (y & z)) << 1;
            end
            for (genvar j = 0; j < N % 3; j++) begin : g_pass
                assign tv[64*(O2 + 2*(N/3) + j) +: 64] = tv[64*(O + 3*(N/3) + j) +: 64];
            end
        end
    endgenerate
    logic [63:0] tree_s, tree_c;
    localparam int TREE_OUT = tree_off(NLVL);
    assign tree_s = tv[64*TREE_OUT       +: 64];
    assign tree_c = tv[64*(TREE_OUT + 1) +: 64];

    logic [5:0] last_iter;   // the iteration count for the latched op (opcode-only)
    assign last_iter = is_div_r ? DIV_ITER[5:0] : MUL_ITER[5:0];

    always_ff @(posedge clk) begin
        if (reset) begin
            running <= 1'b0;
            counter <= 6'd0;
        end else if (start & ~kill & ~running) begin
            running       <= 1'b1;
            counter       <= 6'd0;
            is_div_r      <= is_div;
            hi_r          <= (op[1:0] != 2'b00);      // multiply: take the high word unless MUL
            op1_r         <= op[1];                   // divide: 1 => REM/REMU (remainder)
            neg_q_r       <= a_neg_in ^ b_neg_in;     // quotient sign
            neg_r_r       <= a_neg_in;                // remainder takes the dividend's sign
            special_r     <= special;
            special_val_r <= special_val;
            ms            <= tree_s;                  // multiply: the whole tree, this cycle
            mc            <= tree_c;
            rem           <= {28'b0, div_r0};         // divide: the first digit is done
            quot          <= {mag_a, div_d0};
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
                rem  <= div_rem_n;      // only a divide iterates
                quot <= {quot[27:0], div_digit};
            end
        end
    end

    // --- Result (combinational on the valid cycle) -----------------------------------
    logic [63:0] prod_full;
    logic [31:0] mul_res, q_signed, r_signed, div_res, normal;
    assign prod_full = ms + mc;       // the one carry-propagate add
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
    assert property (@(posedge clk) disable iff (reset) $rose(running) |-> $past(start & ~kill));

    // SVA: constant time. A shadow counter, independent of counter/last_iter, measures each
    // operation from its start cycle to its valid cycle (inclusive). It must equal the
    // documented per-opcode latency, MUL* 2 and DIV*/REM* 9, for every operand, so any early
    // termination or operand-dependent path added later trips this, not just the tests.
    localparam int LAT_MUL = 2, LAT_DIV = 9;
    logic [5:0] lat_cycles;   // cycles since the start cycle (1 on the first busy cycle)
    logic       lat_div;      // op class from the opcode bits at start
    always_ff @(posedge clk) begin
        if (reset)                 lat_cycles <= 6'd0;
        else if (start & ~kill & ~running) begin
            lat_cycles <= 6'd1;
            lat_div    <= op[2];
        end else if (running)      lat_cycles <= lat_cycles + 6'd1;
    end
    assert property (@(posedge clk) disable iff (reset)
        running |-> (valid == ({26'b0, lat_cycles} + 1 == (lat_div ? LAT_DIV : LAT_MUL))));

endmodule
