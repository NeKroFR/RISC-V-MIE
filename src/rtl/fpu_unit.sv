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
//   float -> int                               4
//   int -> float                               5
//   add, sub, mul and the fused forms          7
//   div, sqrt                                 19
//
// Fused path (a * b + c; add is a * 1 + b, mul is a * b + a zero with the product's sign):
//   MUL  carry-save product, distance   ALN  product add, c shifted into place
//   ADD  wide add, magnitude     NRM  count zeros, normalize      RND  round, pack
// Int -> float joins at NRM. Div/sqrt normalize their operands (DNM), run two radix-2 restoring
// steps a cycle (ITR), shift a subnormal result into place (DDN) and join at NRM.
module fpu_unit (
    input  logic        clk,
    input  logic        reset,
    input  logic        start,      // an FP instruction & ~busy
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

    typedef enum logic [3:0] {
        IDLE, MUL, ALN, ADD, NRM, RND, FI1, FI2, I2F, DNM, ITR, DDN, DONE
    } state_t;
    state_t state;
    logic [3:0] iter;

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
    // Operand isolation, as in muldiv_unit: a, b, c only matter on the start cycle.
    logic [31:0] ia, ib, ic;
    assign ia = a & {32{start}};
    assign ib = b & {32{start}};
    assign ic = c & {32{start}};

    state_t first;   // the state after the start cycle: opcode only
    always_comb begin
        case (op)
            OP_ADD, OP_SUB, OP_MUL, OP_MADD, OP_MSUB, OP_NMSUB, OP_NMADD: first = MUL;
            OP_DIV, OP_SQRT: first = DNM;
            OP_F2I, OP_F2U:  first = FI1;
            OP_I2F, OP_U2F:  first = I2F;
            default:         first = DONE;
        endcase
    end

    logic is_addsub, neg_p, neg_c;
    assign is_addsub = (op == OP_ADD) | (op == OP_SUB);
    assign neg_p     = (op == OP_NMSUB) | (op == OP_NMADD);
    assign neg_c     = (op == OP_SUB) | (op == OP_MSUB) | (op == OP_NMADD);

    // --- Latched operation -------------------------------------------------------------
    logic [31:0] ra, rb, rc;
    logic [2:0]  rrm;
    logic [4:0]  r_op;
    logic        r_short;           // a short operation: short_res is the result, not res
    logic        r_sqrt, r_uns;     // sqrt (else div); unsigned integer side of a conversion
    logic [31:0] res;
    logic [4:0]  res_f;

    // Unpack (a subnormal has exponent 1 and no hidden bit).
    logic a_sub, b_sub, c_sub, ainf, binf, cinf, anan, bnan, cnan, azero, bzero, asnan, bsnan, csnan;
    logic [7:0]  ea, eb, ec;
    logic [23:0] ma, mb, mc;
    assign a_sub = ra[30:23] == 8'b0;
    assign b_sub = rb[30:23] == 8'b0;
    assign c_sub = rc[30:23] == 8'b0;
    assign ea    = {ra[30:24], ra[23] | a_sub};
    assign eb    = {rb[30:24], rb[23] | b_sub};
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

    // Special results (NaN, infinity, exact zero, divide by zero): worked out next to the normal
    // path, which runs regardless, and selected at RND.
    logic        sp_r;
    logic [31:0] sp_val;
    logic [4:0]  sp_f;

    // --- MUL: product tree and alignment distance -------------------------------------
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

    // The 79-bit window: c starts at the top [78:55], then 3 guard bits, the product [51:4] and
    // 4 bits below it. c moves right by sh; what falls off is sticky. etop is the (biased)
    // exponent of bit 78. If c is so large that it would have to move left (or the product is
    // zero), it stays at the top and the product sits higher than its true weight: still below
    // c's guard bits, so it rounds the same. etop >= 1 always: either it is ec, or it exceeds ec.
    logic signed [11:0] etop_p, al_dist_n;
    assign etop_p    = $signed({4'b0, ea}) + $signed({4'b0, eb}) - 12'sd99;
    assign al_dist_n = etop_p - $signed({4'b0, ec});

    logic p_sign, inf_zero, inf_sub, fma_nan;
    assign p_sign   = ra[31] ^ rb[31];
    assign inf_zero = (ainf & bzero) | (azero & binf);
    assign inf_sub  = (ainf | binf) & cinf & (p_sign != rc[31]);
    assign fma_nan  = anan | bnan | cnan;

    logic [47:0] ps, pc;          // carry-save product
    logic [23:0] mc_r;
    logic signed [11:0] etop_r, al_dist;
    logic [7:0]  ec_r;
    logic        pzero;           // the product is zero
    logic        psign, csign;    // signs of the product and the addend

    // --- ALN ----------------------------------------------------------------------------
    logic         c_top;          // c stays at the top of the window
    logic [6:0]   sh;
    logic [102:0] c_sh;
    assign c_top = (al_dist <= 0) | pzero;
    assign sh    = c_top ? 7'd0 : (al_dist > 12'sd79) ? 7'd79 : al_dist[6:0];
    assign c_sh = {mc_r, 79'b0} >> sh;
    logic [47:0] prod;
    logic [78:0] cal;
    logic        cst;             // c's bits below the window

    // --- ADD ----------------------------------------------------------------------------
    // Subtraction: product - c. With c's sticky bits set the true value is x + a fraction, and
    // a negative difference has magnitude ~x (plus that fraction), both without a late carry.
    logic        eff_sub, sum_neg;
    logic [79:0] sum_p, sum_c, sum_x, sum_y;
    logic [78:0] mag;
    assign eff_sub = psign ^ csign;
    assign sum_p   = {28'b0, prod, 4'b0};
    assign sum_c   = {1'b0, cal} ^ {80{eff_sub}};
    assign sum_x   = sum_p + sum_c;
    assign sum_y   = sum_p + sum_c + 80'd1;
    assign sum_neg = eff_sub & (cst ? sum_x[79] : sum_y[79]);
    assign mag     = sum_neg ? ~sum_x[78:0] : (eff_sub & ~cst) ? sum_y[78:0] : sum_x[78:0];

    // --- Int -> float -------------------------------------------------------------------
    logic        i_neg;
    logic [31:0] i_abs;
    assign i_neg = ~r_uns & ra[31];
    assign i_abs = i_neg ? -ra : ra;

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
    // The integer part is fi[57:26], then a guard bit and sticky bits.
    logic [7:0]  fi_dist;
    logic [5:0]  fi_sh;
    logic [57:0] fi;
    logic        fi_big, fi_inc, fi_bad, fi_s;   // fi_s: negative (a NaN converts like +inf)
    logic [32:0] fi_mag;
    logic [31:0] fi_sat;
    assign fi_dist = 8'd158 - ra[30:23];
    assign fi_sh   = (fi_dist > 8'd33) ? 6'd33 : fi_dist[5:0];
    assign fi_inc  = round_up(rrm, fi_s, fi[26], fi[25], |fi[24:0]);
    assign fi_mag  = {1'b0, fi[57:26]} + {32'b0, fi_inc};
    assign fi_bad  = fi_big | (r_uns ? (fi_s ? (fi_mag != 33'b0) : fi_mag[32])
                                     : (fi_s ? (fi_mag > 33'h0_8000_0000) : (fi_mag > 33'h0_7FFF_FFFF)));
    assign fi_sat  = r_uns ? {32{~fi_s}} : (fi_s ? 32'h8000_0000 : 32'h7FFF_FFFF);

    // --- Div / sqrt ------------------------------------------------------------------------
    logic [6:0]  la, lb;
    logic [23:0] na, nb;
    logic signed [10:0] xa_n, xb_n, xa, xb, sq_x, e_div, e_sqrt;
    assign la     = lzc128({ma, 104'b0});
    assign lb     = lzc128({mb, 104'b0});
    assign na     = ma << la[4:0];
    assign nb     = mb << lb[4:0];
    assign xa_n   = $signed({3'b0, ea}) - $signed({6'b0, la[4:0]});
    assign xb_n   = $signed({3'b0, eb}) - $signed({6'b0, lb[4:0]});
    // The result's exponent, from the latched operand exponents (there is time during ITR).
    assign e_div  = xa - xb + 11'sd127;
    assign sq_x   = xa - 11'sd127;
    assign e_sqrt = (sq_x >>> 1) + 11'sd127;

    // Restoring recurrence in fixed point, 25 fraction bits: subtract the divisor, or 2q + w for
    // the root (w = this bit's weight); the remainder is kept doubled.
    logic [29:0] rem, dv, t0, t1, d0, d1, rem1, rem2;
    logic [25:0] q, w, q1, q2;
    logic signed [10:0] qe;
    assign t0   = r_sqrt ? {3'b0, q, 1'b0} | {4'b0, w} : dv;
    assign d0   = rem - t0;
    assign q1   = d0[29] ? q : (q | w);
    assign rem1 = (d0[29] ? rem : d0) << 1;
    assign t1   = r_sqrt ? {3'b0, q1, 1'b0} | {5'b0, w[25:1]} : dv;
    assign d1   = rem1 - t1;
    assign q2   = d1[29] ? q1 : (q1 | {1'b0, w[25:1]});
    assign rem2 = (d1[29] ? rem1 : d1) << 1;

    // A quotient below the normals moves right into place (its bits all stay in the window).
    logic signed [10:0] qe_under;
    logic               q_under;
    logic [4:0]         q_sh;
    assign qe_under = 11'sd1 - qe;
    assign q_under  = qe_under > 0;
    assign q_sh     = !q_under ? 5'd0 : (qe_under > 11'sd27) ? 5'd27 : qe_under[4:0];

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

    // --- State -----------------------------------------------------------------------------
    localparam logic [3:0] ITERS = 4'd13;             // 26 quotient bits, two a cycle
    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            iter  <= 4'd0;
        end else begin
            case (state)
                IDLE: if (start & ~kill) state <= first;
                MUL:  state <= ALN;
                ALN:  state <= ADD;
                ADD:  state <= NRM;
                I2F:  state <= NRM;
                FI1:  state <= FI2;
                FI2:  state <= DONE;
                DNM:  begin state <= ITR; iter <= ITERS; end
                ITR:  begin iter <= iter - 4'd1; if (iter == 4'd1) state <= DDN; end
                DDN:  state <= NRM;
                NRM:  state <= RND;
                RND:  state <= DONE;
                default: state <= IDLE;
            endcase
        end
    end

    always_ff @(posedge clk) begin
        case (state)
            IDLE: if (start & ~kill) begin
                ra     <= {ia[31] ^ neg_p, ia[30:0]};
                rb     <= is_addsub ? 32'h3F80_0000 : ib;
                rc     <= is_addsub ? {ib[31] ^ neg_c, ib[30:0]}
                        : (op == OP_MUL) ? {ia[31] ^ ib[31], 31'b0}
                        : {ic[31] ^ neg_c, ic[30:0]};
                rrm    <= rm;
                r_sqrt <= op == OP_SQRT;
                r_uns  <= (op == OP_F2U) | (op == OP_U2F);
                r_op    <= op;
                r_short <= first == DONE;
            end
            MUL: begin
                ps     <= tv[48*TREE_OUT       +: 48];
                pc     <= tv[48*(TREE_OUT + 1) +: 48];
                mc_r   <= mc;
                ec_r    <= ec;
                etop_r  <= etop_p;
                al_dist <= al_dist_n;
                pzero   <= (ma == 24'b0) | (mb == 24'b0);
                psign  <= p_sign;
                csign  <= rc[31];
                sp_r   <= fma_nan | ainf | binf | cinf;
                sp_val <= (fma_nan | inf_zero | inf_sub) ? QNAN
                        : {(ainf | binf) ? p_sign : rc[31], 8'hFF, 23'b0};
                sp_f   <= {asnan | bsnan | csnan | inf_zero | (inf_sub & ~fma_nan), 4'b0};
            end
            ALN: begin
                prod <= ps + pc;
                cal  <= c_sh[102:24];
                cst  <= |c_sh[23:0];
                e    <= c_top ? {2'b0, ec_r} : etop_r[9:0];
            end
            ADD: begin
                m     <= mag;
                mst   <= cst;
                rsign <= sum_neg ? csign : psign;
                zsub  <= eff_sub;
            end
            I2F: begin
                m     <= {i_abs, 47'b0};
                mst   <= 1'b0;
                e     <= 10'd158;
                rsign <= i_neg;
                zsub  <= 1'b0;
                sp_r  <= 1'b0;
            end
            FI1: begin
                fi     <= {ma, 34'b0} >> fi_sh;
                fi_big <= ra[30:23] > 8'd158;
                fi_s   <= ra[31] & ~anan;
            end
            FI2: begin
                res   <= fi_bad ? fi_sat : (fi_s ? -fi_mag[31:0] : fi_mag[31:0]);
                res_f <= {fi_bad, 3'b0, ~fi_bad & (|fi[25:0])};
            end
            DNM: begin
                rem    <= (r_sqrt & ~(ea[0] ^ la[0])) ? {3'b0, na, 3'b0} : {4'b0, na, 2'b0};
                dv     <= {4'b0, nb, 2'b0};
                q      <= 26'b0;
                w      <= {1'b1, 25'b0};
                xa     <= xa_n;
                xb     <= xb_n;
                psign  <= dq_sign;
                sp_r   <= dq_nan | dq_inf | dq_zero;
                sp_val <= dq_nan ? QNAN : {dq_sign, {8{dq_inf}}, 23'b0};
                sp_f   <= {dq_nv, ~r_sqrt & bzero & ~dq_nan & ~ainf, 3'b0};
            end
            ITR: begin
                q   <= q2;
                rem <= rem2;
                w   <= w >> 2;
                qe  <= r_sqrt ? e_sqrt : e_div;
            end
            DDN: begin
                m     <= {q, 53'b0} >> q_sh;
                mst   <= |rem;
                e     <= q_under ? 10'd1 : qe[9:0];
                rsign <= psign;
                zsub  <= 1'b0;
            end
            NRM: begin
                n   <= m << nsh;
                nst <= mst;
                en  <= e - {3'b0, nsh};
            end
            RND: begin
                res   <= sp_r ? sp_val : rnd_res;
                res_f <= sp_r ? sp_f   : rnd_f;
            end
            default: ;
        endcase
    end

    assign busy   = state != IDLE;
    assign valid  = state == DONE;
    assign result = !valid ? 32'b0 : (r_short ? short_res : res);
    assign flags  = !valid ? 5'b0  : (r_short ? {short_nv, 4'b0} : res_f);

    // SVA: constant time. A shadow counter checks each operation's latency against the table in
    // the header, from the opcode alone.
    logic [5:0] lat_cycles, lat_exp;
    always_ff @(posedge clk) begin
        if (reset) lat_cycles <= 6'd0;
        else if (start & ~kill & ~busy) begin
            lat_cycles <= 6'd1;
            case (op)
                OP_ADD, OP_SUB, OP_MUL, OP_MADD, OP_MSUB, OP_NMSUB, OP_NMADD: lat_exp <= 6'd7;
                OP_DIV, OP_SQRT: lat_exp <= 6'd19;
                OP_F2I, OP_F2U:  lat_exp <= 6'd4;
                OP_I2F, OP_U2F:  lat_exp <= 6'd5;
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
