// fpu_unit -- single-precision floating point for Zfinx (phase-v2-5-stretch.md, 5.3).
//
// Multi-cycle, behind the pipeline stall like muldiv_unit and QARMA: a `start` pulse latches the
// operands, `busy` freezes the pipeline, `valid` pulses for one cycle with the result and flags,
// worked out from registers only. IEEE 754-2008 with RISC-V's choices: subnormals in hardware, five
// rounding modes, tininess after rounding, every NaN result is 0x7FC0_0000.
//
// Latency (start cycle to valid cycle, inclusive) depends only on the opcode, never on operands:
// there is no early-out for zeros, infinities, NaNs or subnormals.
//   sign injection, min/max, compares, class   2
//   float -> int                               2
//   int -> float                               3
//   add, sub, mul and the fused forms          5
//   div, sqrt                                  9
//
// Fused path (a * b + c; add is a * 1 + b, mul is a * b + a zero with the product's sign):
//   start  alignment distance                MUL  carry-save product, c shifted into place
//   ADD    product + c, magnitude            NRM  count zeros, normalize      RND  round, pack
// Int -> float takes its magnitude in the start cycle and joins at NRM. Div/sqrt normalize their
// operands in the start cycle, run two radix-4 digits a cycle (ITR; the last cycle does one digit
// and shifts the result into place) and join at RND.
module fpu_unit (
    input  logic        clk,
    input  logic        reset,
    input  logic        start,      // an FP instruction & ~busy
    input  logic        sel,        // early superset of start, for operand isolation only
    input  logic        kill,       // the instruction's fetch faulted or hit a breakpoint: don't run
    input  logic [4:0]  op,         // OP_* below
    input  logic [2:0]  rm,         // resolved rounding mode (0..4)
    input  logic [31:0] a,          // rs1
    input  logic [31:0] b,          // rs2
    input  logic [31:0] c,          // rs3 (fused forms)
    output logic [31:0] result,
    output logic [4:0]  flags,      // NV DZ OF UF NX
    output logic        valid,
    output logic        busy
);
    localparam logic [4:0] OP_ADD = 5'd0,  OP_SUB = 5'd1,  OP_MUL = 5'd2,  OP_MADD = 5'd3,
                           OP_MSUB = 5'd4, OP_NMSUB = 5'd5, OP_NMADD = 5'd6, OP_DIV = 5'd7,
                           OP_SQRT = 5'd8, OP_SGNJ = 5'd9, OP_SGNJN = 5'd10, OP_SGNJX = 5'd11,
                           OP_MIN = 5'd12, OP_MAX = 5'd13, OP_EQ = 5'd14, OP_LT = 5'd15,
                           OP_LE = 5'd16,  OP_CLASS = 5'd17, OP_F2I = 5'd18, OP_F2U = 5'd19,
                           OP_I2F = 5'd20, OP_U2F = 5'd21;
    localparam logic [31:0] QNAN = 32'h7FC0_0000;

    typedef enum logic [2:0] {
        IDLE, MUL, ADD, NRM, RND, ITR, FI, SHT
    } state_t;
    state_t state;
    logic [2:0] iter;

    // --- Helpers ---------------------------------------------------------------------
    function automatic logic round_up(input logic [2:0] mode, input logic sign, input logic lsb,
                                      input logic g, input logic s);
        case (mode)
            3'd0:    round_up = g & (s | lsb);      // RNE
            3'd2:    round_up = sign & (g | s);     // RDN
            3'd3:    round_up = ~sign & (g | s);    // RUP
            3'd4:    round_up = g;                  // RMM
            default: round_up = 1'b0;               // RTZ
        endcase
    endfunction

    // Leading zeros of a 128-bit word (all zero: 127), as a tree: each level joins two halves,
    // taking the upper one's count if it has a one, else the lower one's plus the half's width.
    function automatic logic [6:0] lzc128(input logic [127:0] x);
        logic [127:0] v;
        logic [7*128-1:0] k;       // the 7-bit counts, flat (older yosys: no packed 2-D)
        v = x;
        k = '0;
        for (int l = 0; l < 7; l++)
            for (int i = 0; i < (64 >> l); i++) begin
                k[7*i +: 7] = v[2*i+1] ? k[7*(2*i+1) +: 7] : k[7*(2*i) +: 7];
                k[7*i + l]  = ~v[2*i+1];
                v[i]        = v[2*i+1] | v[2*i];
            end
        lzc128 = k[6:0];
    endfunction

    // --- Start cycle -----------------------------------------------------------------
    // Operand isolation: a, b, c only matter on the start cycle. `start` itself comes too late to
    // gate them (the start cycle works on them), hence `sel`.
    logic [31:0] ia, ib, ic;
    assign ia = a & {32{sel}};
    assign ib = b & {32{sel}};
    assign ic = c & {32{sel}};

    state_t first;   // the state after the start cycle: opcode only
    always_comb begin
        case (op)
            OP_ADD, OP_SUB, OP_MUL, OP_MADD, OP_MSUB, OP_NMSUB, OP_NMADD: first = MUL;
            OP_DIV, OP_SQRT: first = ITR;
            OP_F2I, OP_F2U:  first = FI;
            OP_I2F, OP_U2F:  first = NRM;
            default:         first = SHT;
        endcase
    end

    logic is_addsub, neg_p, neg_c;
    assign is_addsub = (op == OP_ADD) | (op == OP_SUB);
    assign neg_p     = (op == OP_NMSUB) | (op == OP_NMADD);
    assign neg_c     = (op == OP_SUB) | (op == OP_MSUB) | (op == OP_NMADD);

    // The operands of a * b + c.
    logic [31:0] fa, fb, fc;
    assign fa = {ia[31] ^ neg_p, ia[30:0]};
    assign fb = is_addsub ? 32'h3F80_0000 : ib;
    assign fc = is_addsub ? {ib[31] ^ neg_c, ib[30:0]}
              : (op == OP_MUL) ? {ia[31] ^ ib[31], 31'b0}
              : {ic[31] ^ neg_c, ic[30:0]};

    // Alignment. The 79-bit window: c starts at the top [78:55], then 3 guard bits, the product
    // [51:4] and 4 bits below it. c moves right by al_dist; what falls off is sticky. etop is the
    // (biased) exponent of bit 78. If c is so large that it would have to move left (or the product
    // is zero), it stays at the top and the product sits higher than its true weight: still below
    // c's guard bits, so it rounds the same. etop >= 1 always: either it is ec, or it exceeds ec.
    //   etop = ea + eb - 99        al_dist = etop - ec = (ea + eb + ~ec) - 98, in carry-save form
    function automatic logic [7:0] bexp(input logic [7:0] x);   // a subnormal has exponent 1
        bexp = {x[7:1], x[0] | (x == 8'b0)};
    endfunction
    logic [11:0] xea, xeb, xec, cs_s, cs_c, etop_n, al_dist_n;
    assign xea       = {4'b0, bexp(fa[30:23])};
    assign xeb       = {4'b0, bexp(fb[30:23])};
    assign xec       = ~{4'b0, bexp(fc[30:23])};
    assign cs_s      = xea ^ xeb ^ xec;
    assign cs_c      = {(xea[10:0] & xeb[10:0]) | (xea[10:0] & xec[10:0]) | (xeb[10:0] & xec[10:0]), 1'b0};
    assign al_dist_n = cs_s + cs_c - 12'd98;
    assign etop_n    = xea + xeb - 12'd99;

    // Int -> float: the magnitude, normalized at NRM.
    logic        i_neg;
    logic [31:0] i_abs;
    assign i_neg = (op == OP_I2F) & ia[31];
    assign i_abs = i_neg ? -ia : ia;

    // Float -> int: the integer part ends up in fi[57:26], then a guard bit and sticky bits.
    logic [7:0]  fi_dist;
    logic [5:0]  fi_sh;
    logic [57:0] fi_n;
    assign fi_dist = 8'd158 - ia[30:23];
    assign fi_sh   = (fi_dist > 8'd33) ? 6'd33 : fi_dist[5:0];
    assign fi_n    = {|ia[30:23], ia[22:0], 34'b0} >> fi_sh;

    // Div / sqrt: normalized operands and their exponents.
    logic [6:0]  la, lb;
    logic [23:0] ua, ub, na, nb;
    logic signed [10:0] xa_n, xb_n;
    assign ua   = {|ia[30:23], ia[22:0]};
    assign ub   = {|ib[30:23], ib[22:0]};
    assign la   = lzc128({ua, 104'b0});
    assign lb   = lzc128({ub, 104'b0});
    assign na   = ua << la[4:0];
    assign nb   = ub << lb[4:0];
    assign xa_n = $signed({3'b0, bexp(ia[30:23])}) - $signed({6'b0, la[4:0]});
    assign xb_n = $signed({3'b0, bexp(ib[30:23])}) - $signed({6'b0, lb[4:0]});

    // --- Latched operation -------------------------------------------------------------
    logic [31:0] ra, rb, rc;
    logic [2:0]  rrm;
    logic [4:0]  r_op;
    logic        r_sqrt, r_div, r_uns, r_i2f;   // sqrt; div; unsigned integer side; int -> float

    // Unpack (a subnormal has exponent 1 and no hidden bit).
    logic a_sub, b_sub, c_sub, ainf, binf, cinf, anan, bnan, cnan, azero, bzero, asnan, bsnan, csnan;
    logic [7:0]  ec;
    logic [23:0] ma, mb, mc;
    assign a_sub = ra[30:23] == 8'b0;
    assign b_sub = rb[30:23] == 8'b0;
    assign c_sub = rc[30:23] == 8'b0;
    assign ec    = {rc[30:24], rc[23] | c_sub};
    assign ma    = {~a_sub, ra[22:0]};
    assign mb    = {~b_sub, rb[22:0]};
    assign mc    = {~c_sub, rc[22:0]};
    assign anan  = (&ra[30:23]) & (|ra[22:0]);
    assign bnan  = (&rb[30:23]) & (|rb[22:0]);
    assign cnan  = (&rc[30:23]) & (|rc[22:0]);
    assign ainf  = (&ra[30:23]) & ~(|ra[22:0]);
    assign binf  = (&rb[30:23]) & ~(|rb[22:0]);
    assign cinf  = (&rc[30:23]) & ~(|rc[22:0]);
    assign azero = ra[30:0] == 31'b0;
    assign bzero = rb[30:0] == 31'b0;
    assign asnan = anan & ~ra[22];
    assign bsnan = bnan & ~rb[22];
    assign csnan = cnan & ~rc[22];

    // The short operations are worked out from the latched operands on the valid cycle: the register
    // file's outputs come too late in the start cycle to compare them there.
    logic mag_lt, mag_eq, ord_lt, both_zero, f_lt, f_eq, pick_a;
    logic [31:0] short_res;
    logic [9:0]  cls;
    logic        short_nv;
    assign mag_lt    = ra[30:0] < rb[30:0];
    assign mag_eq    = ra[30:0] == rb[30:0];
    assign ord_lt    = (ra[31] != rb[31]) ? ra[31]          // -0 < +0 here (min/max)
                     : ra[31] ? ~(mag_lt | mag_eq) : mag_lt;
    assign both_zero = (ra[30:0] == 31'b0) & (rb[30:0] == 31'b0);
    assign f_lt      = ord_lt & ~both_zero;
    assign f_eq      = (ra == rb) | both_zero;
    assign pick_a    = bnan | (~anan & (ord_lt ^ (r_op == OP_MAX)));
    always_comb begin
        cls    = 10'b0;
        cls[0] = ra[31] & (&ra[30:23]) & ~anan;
        cls[1] = ra[31] & (|ra[30:23]) & ~(&ra[30:23]);
        cls[2] = ra[31] & ~(|ra[30:23]) & (|ra[22:0]);
        cls[3] = ra[31] & ~(|ra[30:0]);
        cls[4] = ~ra[31] & ~(|ra[30:0]);
        cls[5] = ~ra[31] & ~(|ra[30:23]) & (|ra[22:0]);
        cls[6] = ~ra[31] & (|ra[30:23]) & ~(&ra[30:23]);
        cls[7] = ~ra[31] & (&ra[30:23]) & ~anan;
        cls[8] = anan & ~ra[22];
        cls[9] = anan & ra[22];
    end
    always_comb begin
        short_nv = 1'b0;
        case (r_op)
            OP_SGNJ:  short_res = {rb[31], ra[30:0]};
            OP_SGNJN: short_res = {~rb[31], ra[30:0]};
            OP_SGNJX: short_res = {ra[31] ^ rb[31], ra[30:0]};
            OP_MIN, OP_MAX: begin
                short_res = (anan & bnan) ? QNAN : (pick_a ? ra : rb);
                short_nv  = asnan | bsnan;
            end
            OP_EQ: begin
                short_res = {31'b0, f_eq & ~anan & ~bnan};
                short_nv  = asnan | bsnan;
            end
            OP_LT: begin
                short_res = {31'b0, f_lt & ~anan & ~bnan};
                short_nv  = anan | bnan;
            end
            OP_LE: begin
                short_res = {31'b0, (f_lt | f_eq) & ~anan & ~bnan};
                short_nv  = anan | bnan;
            end
            default: short_res = {22'b0, cls};
        endcase
    end

    // Special results (NaN, infinity, exact zero, divide by zero): worked out from the latched
    // operands next to the normal path, which runs regardless, and selected at RND.
    logic        sp_r;
    logic [31:0] sp_val;
    logic [4:0]  sp_f;

    // --- MUL: product tree, c's alignment -------------------------------------
    // 24 partial products through a Wallace tree of 3:2 compressors (as in muldiv_unit):
    // 24 -> 16 -> 11 -> 8 -> 6 -> 4 -> 3 -> 2.
    localparam int NPP = 24, NLVL = 7;
    function automatic int tree_n(input int l);
        int n;
        n = NPP;
        for (int i = 0; i < l; i++) n = (n / 3) * 2 + (n % 3);
        tree_n = n;
    endfunction
    function automatic int tree_off(input int l);
        int n, o;
        n = NPP; o = 0;
        for (int i = 0; i < l; i++) begin o = o + n; n = (n / 3) * 2 + (n % 3); end
        tree_off = o;
    endfunction
    localparam int TREE_OUT = tree_off(NLVL);
    logic [48*(TREE_OUT+2)-1:0] tv /*verilator split_var*/;
    generate
        for (genvar k = 0; k < NPP; k++) begin : g_pp
            assign tv[48*k +: 48] = {24'b0, ma & {24{mb[k]}}} << k;
        end
        for (genvar l = 0; l < NLVL; l++) begin : g_lvl
            localparam int N = tree_n(l), O = tree_off(l), O2 = tree_off(l + 1);
            for (genvar g = 0; g < N / 3; g++) begin : g_csa
                wire [47:0] x = tv[48*(O + 3*g)     +: 48];
                wire [47:0] y = tv[48*(O + 3*g + 1) +: 48];
                wire [47:0] z = tv[48*(O + 3*g + 2) +: 48];
                assign tv[48*(O2 + 2*g)     +: 48] = x ^ y ^ z;
                assign tv[48*(O2 + 2*g + 1) +: 48] = ((x & y) | (x & z) | (y & z)) << 1;
            end
            for (genvar j = 0; j < N % 3; j++) begin : g_pass
                assign tv[48*(O2 + 2*(N/3) + j) +: 48] = tv[48*(O + 3*(N/3) + j) +: 48];
            end
        end
    endgenerate

    logic p_sign, inf_zero, inf_sub, fma_nan;
    assign p_sign   = ra[31] ^ rb[31];
    assign inf_zero = (ainf & bzero) | (azero & binf);
    assign inf_sub  = (ainf | binf) & cinf & (p_sign != rc[31]);
    assign fma_nan  = anan | bnan | cnan;

    logic signed [11:0] etop_r, al_dist;
    logic         c_top;          // c stays at the top of the window
    logic [6:0]   sh;
    logic [102:0] c_sh;
    assign c_top = (al_dist <= 0) | azero | bzero;
    assign sh    = c_top ? 7'd0 : (al_dist > 12'sd79) ? 7'd79 : al_dist[6:0];
    assign c_sh  = {mc, 79'b0} >> sh;

    logic [47:0] ps, pc;          // carry-save product: ps + pc is exact, no carry out of bit 47
    logic [78:0] cal;
    logic        cst;             // c's bits below the window

    // --- ADD ----------------------------------------------------------------------------
    // Subtraction: product - c. With c's sticky bits set the true value is x + a fraction, and
    // a negative difference has magnitude ~x (plus that fraction), both without a late carry.
    logic        eff_sub, sum_neg;
    logic [79:0] ad_p, ad_q, ad_c, ad_s, ad_k, sum_x, sum_y;
    logic [78:0] mag;
    assign eff_sub = p_sign ^ rc[31];
    assign ad_p    = {28'b0, ps, 4'b0};
    assign ad_q    = {28'b0, pc, 4'b0};
    assign ad_c    = {1'b0, cal} ^ {80{eff_sub}};
    assign ad_s    = ad_p ^ ad_q ^ ad_c;
    assign ad_k    = {(ad_p[78:0] & ad_q[78:0]) | (ad_p[78:0] & ad_c[78:0]) | (ad_q[78:0] & ad_c[78:0]), 1'b0};
    assign sum_x   = ad_s + ad_k;
    assign sum_y   = ad_s + {ad_k[79:1], 1'b1};
    assign sum_neg = eff_sub & (cst ? sum_x[79] : sum_y[79]);
    assign mag     = sum_neg ? ~sum_x[78:0] : (eff_sub & ~cst) ? sum_y[78:0] : sum_x[78:0];

    // --- NRM: shift out the leading zeros, but not below exponent 1 (subnormal) ---------
    // A marker bit e - 1 places from the top stops the count there, instead of a compare
    // between the count and the limit.
    logic [78:0]  m;              // magnitude, bit 78 has exponent e
    logic         mst;            // sticky below m
    logic [9:0]   e;              // >= 1
    logic         rsign, zsub;    // result sign; a zero here is x - x (sign by rounding mode)
    logic [9:0]   e_lim;
    logic [127:0] mark;
    logic [6:0]   nsh;
    assign e_lim = e - 10'd1;
    assign mark  = (e_lim[9:7] == 3'b0) ? ({1'b1, 127'b0} >> e_lim[6:0]) : 128'b0;
    assign nsh   = lzc128({m, 49'b0} | mark);

    // --- RND ----------------------------------------------------------------------------
    logic [78:0] n;
    logic        nst;
    logic [9:0]  en;
    logic        g, s, inc, inexact, tiny, zero_exact, ovf, ovf_inf, rs;
    logic [32:0] packed_r;
    logic [31:0] rnd_res;
    logic [4:0]  rnd_f;
    assign zero_exact = (n == 79'b0) & ~nst;
    assign rs         = (zero_exact & zsub) ? (rrm == 3'd2) : rsign;
    assign g          = n[54];
    assign s          = (|n[53:0]) | nst;
    assign inexact    = g | s;
    assign inc        = round_up(rrm, rs, n[55], g, s);
    assign packed_r   = {n[78] ? en : 10'd0, n[77:55]} + {32'b0, inc};
    assign ovf        = packed_r[32:23] >= 10'd255;
    assign ovf_inf    = (rrm == 3'd0) | (rrm == 3'd4) | (rrm == 3'd2 & rs) | (rrm == 3'd3 & ~rs);
    // Tiny after rounding: below the normals, unless rounding to 24 bits with no exponent limit
    // (one bit further down) would carry up to the smallest normal.
    assign tiny       = ~n[78] & ~((&n[77:54]) & round_up(rrm, rs, 1'b1, n[53], (|n[52:0]) | nst));
    assign rnd_res    = ovf ? (ovf_inf ? {rs, 8'hFF, 23'b0} : {rs, 8'hFE, 23'h7F_FFFF})
                            : {rs, packed_r[30:0]};
    assign rnd_f      = {2'b00, ovf, tiny & inexact, inexact | ovf};

    // --- Float -> int --------------------------------------------------------------------
    logic [57:0] fi;                              // shifted in the start cycle, kept in m
    logic        fi_big, fi_inc, fi_bad, fi_s;    // fi_s: negative (a NaN converts like +inf)
    logic [32:0] fi_mag;
    logic [31:0] fi_sat;
    assign fi     = m[78:21];
    assign fi_big = ra[30:23] > 8'd158;
    assign fi_s   = ra[31] & ~anan;
    assign fi_inc  = round_up(rrm, fi_s, fi[26], fi[25], |fi[24:0]);
    assign fi_mag  = {1'b0, fi[57:26]} + {32'b0, fi_inc};
    assign fi_bad  = fi_big | (r_uns ? (fi_s ? (fi_mag != 33'b0) : fi_mag[32])
                                     : (fi_s ? (fi_mag > 33'h0_8000_0000) : (fi_mag > 33'h0_7FFF_FFFF)));
    assign fi_sat  = r_uns ? {32{~fi_s}} : (fi_s ? 32'h8000_0000 : 32'h7FFF_FFFF);

    // --- Div / sqrt ------------------------------------------------------------------------
    // The result's exponent, from the normalized operands' (there is time during ITR).
    logic signed [10:0] xa, xb, sq_x, e_div, e_sqrt, qe;
    assign e_div  = xa - xb + 11'sd127;
    assign sq_x   = xa - 11'sd127;
    assign e_sqrt = (sq_x >>> 1) + 11'sd127;

    // Restoring radix-4 recurrence in fixed point, 25 fraction bits. A digit d (weight w/2, w/2 * 2)
    // subtracts d * dv, or 2d * q + d^2 * w/2 for the root; the remainder is kept doubled, so the
    // digit is the largest d with 2 rem - T(d) >= 0. x - t is worked out as ~(~x + t).
    logic [29:0] rem, dv;
    logic [25:0] q, w;
    function automatic logic [55:0] digit(input logic [29:0] r, input logic [25:0] q_in,
                                          input logic [25:0] w_in, input logic [29:0] d_in,
                                          input logic root);
        logic [31:0] x, t1, t2, t3, cs, ck, d1, d2, d3, d;
        logic [1:0]  dg;
        x  = {1'b0, r, 1'b0};
        t1 = root ? {5'b0, q_in, 1'b0} | {7'b0, w_in[25:1]} : {2'b0, d_in};       // T(1)
        t2 = root ? {4'b0, q_in, 2'b0} | {5'b0, w_in, 1'b0} : {1'b0, d_in, 1'b0}; // T(2)
        t3 = root ? {4'b0, q_in, 2'b0} | {4'b0, w_in, 2'b0} : {1'b0, d_in, 1'b0}; // T(3) - T(1)
        cs = ~x ^ t1 ^ t3;
        ck = {(~x[30:0] & t1[30:0]) | (~x[30:0] & t3[30:0]) | (t1[30:0] & t3[30:0]), 1'b0};
        d1 = ~(~x + t1);
        d2 = ~(~x + t2);
        d3 = ~(cs + ck);
        dg = ~d3[31] ? 2'd3 : ~d2[31] ? 2'd2 : ~d1[31] ? 2'd1 : 2'd0;
        d  = ~d3[31] ? d3 : ~d2[31] ? d2 : ~d1[31] ? d1 : x;
        digit = {d[28:0], 1'b0, q_in | ({26{dg[1]}} & w_in) | ({26{dg[0]}} & {1'b0, w_in[25:1]})};
    endfunction
    logic [29:0] rem1, rem2;
    logic [25:0] q1, q2;
    assign {rem1, q1} = digit(rem,  q,  w,                dv, r_sqrt);
    assign {rem2, q2} = digit(rem1, q1, {2'b0, w[25:2]},  dv, r_sqrt);

    // The result in place for rounding: the quotient's first bit may be 0 (one place left, unless
    // that takes it below the normals), and a result below the normals moves right (its bits all
    // stay in the window).
    logic signed [10:0] qe_under;
    logic [4:0]         q_sh;
    logic               q_ge2, q_left;
    assign qe_under = 11'sd1 - qe;
    assign q_left   = ~q1[25] & q_ge2;

    logic dq_nan, dq_nv, dq_inf, dq_zero, dq_sign;
    always_comb begin
        if (r_sqrt) begin
            dq_sign = ra[31];                         // only -0 keeps a sign
            dq_nv   = asnan | (ra[31] & ~azero & ~anan);
            dq_nan  = anan | dq_nv;
            dq_inf  = ainf;
            dq_zero = azero;
        end else begin
            dq_sign = p_sign;
            dq_nv   = asnan | bsnan | (azero & bzero) | (ainf & binf);
            dq_nan  = anan | bnan | dq_nv;
            dq_inf  = ainf | bzero;
            dq_zero = azero | binf;
        end
    end

    always_comb begin
        if (r_sqrt | r_div) begin
            sp_r   = dq_nan | dq_inf | dq_zero;
            sp_val = dq_nan ? QNAN : {dq_sign, {8{dq_inf}}, 23'b0};
            sp_f   = {dq_nv, ~r_sqrt & bzero & ~dq_nan & ~ainf, 3'b0};
        end else begin
            sp_r   = ~r_i2f & (fma_nan | ainf | binf | cinf);
            sp_val = (fma_nan | inf_zero | inf_sub) ? QNAN
                   : {(ainf | binf) ? p_sign : rc[31], 8'hFF, 23'b0};
            sp_f   = {asnan | bsnan | csnan | inf_zero | (inf_sub & ~fma_nan), 4'b0};
        end
    end

    // --- State -----------------------------------------------------------------------------
    localparam logic [2:0] ITERS = 3'd7;              // 26 quotient bits: six times 4, then 2
    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            iter  <= 3'd0;
        end else begin
            case (state)
                IDLE: begin
                    if (start & ~kill) state <= first;
                    iter <= ITERS;
                end
                MUL:  state <= ADD;
                ADD:  state <= NRM;
                NRM:  state <= RND;
                ITR:  begin iter <= iter - 3'd1; if (iter == 3'd1) state <= RND; end
                default: state <= IDLE;     // RND, FI, SHT: the valid cycle
            endcase
        end
    end

    always_ff @(posedge clk) begin
        case (state)
            IDLE: if (start & ~kill) begin
                ra      <= fa;
                rb      <= fb;
                rc      <= fc;
                rrm     <= rm;
                r_op    <= op;
                r_sqrt  <= op == OP_SQRT;
                r_div   <= op == OP_DIV;
                r_uns   <= op == OP_F2U;
                r_i2f   <= (op == OP_I2F) | (op == OP_U2F);
                etop_r  <= etop_n;
                al_dist <= al_dist_n;
                m       <= (first == NRM) ? {i_abs, 47'b0} : {fi_n, 21'b0};
                mst     <= 1'b0;
                e       <= 10'd158;
                rsign   <= i_neg;
                zsub    <= 1'b0;
                rem     <= ((op == OP_SQRT) & ~(ia[23] ^ la[0] ^ ~(|ia[30:23]))) ? {3'b0, na, 3'b0}
                                                                                 : {4'b0, na, 2'b0};
                dv      <= {4'b0, nb, 2'b0};
                q       <= 26'b0;
                w       <= {1'b1, 25'b0};
                xa      <= xa_n;
                xb      <= xb_n;
            end
            MUL: begin
                ps  <= tv[48*TREE_OUT       +: 48];
                pc  <= tv[48*(TREE_OUT + 1) +: 48];
                cal <= c_sh[102:24];
                cst <= |c_sh[23:0];
                e   <= c_top ? {2'b0, ec} : etop_r[9:0];
            end
            ADD: begin
                m     <= mag;
                mst   <= cst;
                rsign <= sum_neg ? rc[31] : p_sign;
                zsub  <= eff_sub;
            end
            NRM: begin
                n   <= m << nsh;
                nst <= mst;
                en  <= e - {3'b0, nsh};
            end
            ITR: begin
                q     <= q2;
                rem   <= rem2;
                w     <= w >> 4;
                qe    <= r_sqrt ? e_sqrt : e_div;
                q_sh  <= (qe_under <= 0) ? 5'd0 : (qe_under > 11'sd27) ? 5'd27 : qe_under[4:0];
                q_ge2 <= qe >= 11'sd2;
                rsign <= dq_sign;
                n     <= q_left ? {q1[24:0], 54'b0} : {q1, 53'b0} >> q_sh;
                nst   <= |rem1;
                en    <= qe[9:0] - {9'b0, q_left};
            end
            default: ;
        endcase
    end

    assign busy   = state != IDLE;
    assign valid  = (state == RND) | (state == FI) | (state == SHT);
    always_comb begin
        result = 32'b0;
        flags  = 5'b0;
        case (state)
            RND: begin
                result = sp_r ? sp_val : rnd_res;
                flags  = sp_r ? sp_f   : rnd_f;
            end
            FI: begin
                result = fi_bad ? fi_sat : (fi_s ? -fi_mag[31:0] : fi_mag[31:0]);
                flags  = {fi_bad, 3'b0, ~fi_bad & (|fi[25:0])};
            end
            SHT: begin
                result = short_res;
                flags  = {short_nv, 4'b0};
            end
            default: ;
        endcase
    end

    // SVA: constant time. A shadow counter checks each operation's latency against the table in
    // the header, from the opcode alone.
    logic [5:0] lat_cycles, lat_exp;
    always_ff @(posedge clk) begin
        if (reset) lat_cycles <= 6'd0;
        else if (start & ~kill & ~busy) begin
            lat_cycles <= 6'd1;
            case (op)
                OP_ADD, OP_SUB, OP_MUL, OP_MADD, OP_MSUB, OP_NMSUB, OP_NMADD: lat_exp <= 6'd5;
                OP_DIV, OP_SQRT: lat_exp <= 6'd9;
                OP_F2I, OP_F2U:  lat_exp <= 6'd2;
                OP_I2F, OP_U2F:  lat_exp <= 6'd3;
                default:         lat_exp <= 6'd2;
            endcase
        end else if (busy) lat_cycles <= lat_cycles + 6'd1;
    end
    assert property (@(posedge clk) disable iff (reset)
        busy |-> (valid == (lat_cycles + 6'd1 == lat_exp)));
    assert property (@(posedge clk) disable iff (reset) $rose(busy) |-> $past(start & ~kill));
    // The exponent at the top of the window never needs a right shift (see MUL).
    assert property (@(posedge clk) disable iff (reset) (state == NRM) |-> (e != 10'd0));
endmodule
