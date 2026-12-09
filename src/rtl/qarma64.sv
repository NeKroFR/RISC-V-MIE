// QARMA-64-5 block cipher for PAC. See docs/2016-444.pdf (Avanzi 2016) Appendix A.1:
// r=5, S-box sigma_0, M = Q = M4,2 = circ(0, rho, rho^2, rho). KAT: sim/verilator/kat/.
//
// Schedule (paper Figure 3, "Algorithm QARMAr Encryption"), as 13 numbered steps:
//
//   whitening          IS = P ^ w0
//   Steps 1-5    : forward loop, i=0..4   IS = R(IS, k0+T+c_i)   (i=0 is a short round)
//   Step  6      : IS = R(IS, w1+T)                              (full forward round)
//   Step  7      : IS = Reflector(IS, k1) = InvShuffle(Mix(Shuffle(IS)) ^ k1)
//   Step  8      : IS = Rbar(IS, w0+T)                           (full BACKWARD round)
//   Steps 9-13   : backward loop, i=4..0  IS = Rbar(IS, k0+T+c_i+alpha)  (i=0 short;
//                                          tweak updates before this round, not after)
//   final whitening    result = IS ^ w1
//
// Hardware: 7 cycles, two steps per cycle (perf C3; was one step per cycle, 15 cycles):
//   start cycle = whitening + step 1; cycles 2..6 = steps {2,3} {4,5} {6,7} {8,9} {10,11};
//   cycle 7 = steps {12,13} + final whitening, result combinational, `valid` high.
//
// R = AddRoundTweakey -> ShuffleCells -> MixColumns -> SubCells; Rbar is its exact
// inverse. A short round (i=0, either loop) skips ShuffleCells/MixColumns. k1 = k0,
// w1 = omega(w0). Tweak update = ShuffleCells-by-h, then a 4-bit LFSR on cells
// {0,1,3,4,8,11,13} only.
//
// Two easy-to-miss details, both required to match the published test vector: step 8 is
// a BACKWARD round despite being labeled "R" like step 6 in the paper's algorithm box,
// and omega's XOR term lands on the rotated result's bit 0, not bit 63.

module qarma64 (
    input  logic        clk,
    input  logic        reset,
    input  logic        start,
    input  logic [63:0] plaintext,
    input  logic [63:0] tweak,
    input  logic [127:0] key,       // {w0, k0} = {key[127:64], key[63:0]}
    output logic [63:0] result,
    output logic        valid,
    output logic        busy
);

    // omega(W): rotate W right 1, then XOR W's original bit 63 into the result's bit 0.
    // Derives w1 from w0 (key specialisation, spec section 2.2).
    function automatic [63:0] omega(input [63:0] x);
        logic [63:0] ror1;
        ror1 = {x[0], x[63:1]};
        omega = ror1 ^ {63'b0, x[63]};
    endfunction

    // sigma_0: 4-bit S-box (involution, so encrypt = decrypt). Paper eq: sigma0 =
    // [0,14,2,10,9,15,8,11,6,4,3,7,13,12,1,5].
    function automatic [3:0] sbox(input [3:0] x);
        case (x)
            4'h0: sbox = 4'h0;  4'h1: sbox = 4'hE;
            4'h2: sbox = 4'h2;  4'h3: sbox = 4'hA;
            4'h4: sbox = 4'h9;  4'h5: sbox = 4'hF;
            4'h6: sbox = 4'h8;  4'h7: sbox = 4'hB;
            4'h8: sbox = 4'h6;  4'h9: sbox = 4'h4;
            4'hA: sbox = 4'h3;  4'hB: sbox = 4'h7;
            4'hC: sbox = 4'hD;  4'hD: sbox = 4'hC;
            4'hE: sbox = 4'h1;  4'hF: sbox = 4'h5;
        endcase
    endfunction

    // Apply S-box to all 16 nibbles in parallel
    function automatic [63:0] subcells(input [63:0] s);
        for (int i = 0; i < 16; i++)
            subcells[i*4 +: 4] = sbox(s[i*4 +: 4]);
    endfunction

    // ShuffleCells: nibble permutation tau (spec table 1)
    // tau = {0,11,6,13,10,1,12,7,5,14,3,8,15,4,9,2}
    // Nibble 0 is the MSB (bits [63:60]), nibble 15 is the LSB (bits [3:0]).
    function automatic [63:0] shuffle_cells(input [63:0] s);
        logic [3:0] n_in  [16];
        logic [3:0] n_out [16];
        for (int i = 0; i < 16; i++)
            n_in[i] = s[(15-i)*4 +: 4];
        n_out[0]  = n_in[0];   n_out[1]  = n_in[11];
        n_out[2]  = n_in[6];   n_out[3]  = n_in[13];
        n_out[4]  = n_in[10];  n_out[5]  = n_in[1];
        n_out[6]  = n_in[12];  n_out[7]  = n_in[7];
        n_out[8]  = n_in[5];   n_out[9]  = n_in[14];
        n_out[10] = n_in[3];   n_out[11] = n_in[8];
        n_out[12] = n_in[15];  n_out[13] = n_in[4];
        n_out[14] = n_in[9];   n_out[15] = n_in[2];
        for (int i = 0; i < 16; i++)
            shuffle_cells[(15-i)*4 +: 4] = n_out[i];
    endfunction

    // Inverse of ShuffleCells (tau^-1)
    function automatic [63:0] inv_shuffle_cells(input [63:0] s);
        logic [3:0] n_in  [16];
        logic [3:0] n_out [16];
        for (int i = 0; i < 16; i++)
            n_in[i] = s[(15-i)*4 +: 4];
        n_out[0]  = n_in[0];   n_out[1]  = n_in[5];
        n_out[2]  = n_in[15];  n_out[3]  = n_in[10];
        n_out[4]  = n_in[13];  n_out[5]  = n_in[8];
        n_out[6]  = n_in[2];   n_out[7]  = n_in[7];
        n_out[8]  = n_in[11];  n_out[9]  = n_in[14];
        n_out[10] = n_in[4];   n_out[11] = n_in[1];
        n_out[12] = n_in[6];   n_out[13] = n_in[3];
        n_out[14] = n_in[9];   n_out[15] = n_in[12];
        for (int i = 0; i < 16; i++)
            inv_shuffle_cells[(15-i)*4 +: 4] = n_out[i];
    endfunction

    // One nibble's worth of rho = "multiply by X in F2[X]/(X^4+1)" = left-rotate 1 bit.
    function automatic [3:0] rho(input [3:0] x);
        rho = {x[2:0], x[3]};
    endfunction

    // MixColumns = multiplication by M = Q = M4,2 = circ(0, rho, rho^2, rho) (spec
    // Appendix A.1 / section 3.1.2). Involutory, so the same function serves as the
    // pseudo-reflector's "multiply by Q" too. State is a 4x4 nibble matrix, row-major:
    //   n0  n1  n2  n3       Each column j is {n_j, n_{j+4}, n_{j+8}, n_{j+12}}.
    //   n4  n5  n6  n7
    //   n8  n9  n10 n11
    //   n12 n13 n14 n15
    function automatic [63:0] mix_columns(input [63:0] s);
        logic [3:0] n [16];
        logic [3:0] m [16];
        logic [3:0] v0, v1, v2, v3;
        for (int i = 0; i < 16; i++)
            n[i] = s[(15-i)*4 +: 4];
        for (int col = 0; col < 4; col++) begin
            v0 = n[col]; v1 = n[col+4]; v2 = n[col+8]; v3 = n[col+12];
            m[col]    = rho(v1) ^ rho(rho(v2)) ^ rho(v3);
            m[col+4]  = rho(v0) ^ rho(v2)       ^ rho(rho(v3));
            m[col+8]  = rho(rho(v0)) ^ rho(v1)  ^ rho(v3);
            m[col+12] = rho(v0) ^ rho(rho(v1))  ^ rho(v2);
        end
        for (int i = 0; i < 16; i++)
            mix_columns[(15-i)*4 +: 4] = m[i];
    endfunction

    // Forward tweak cell permutation h (spec table 2)
    function automatic [63:0] permute_tweak(input [63:0] t);
        logic [3:0] n_in  [16];
        logic [3:0] n_out [16];
        for (int i = 0; i < 16; i++)
            n_in[i] = t[(15-i)*4 +: 4];
        n_out[0]  = n_in[6];   n_out[1]  = n_in[5];
        n_out[2]  = n_in[14];  n_out[3]  = n_in[15];
        n_out[4]  = n_in[0];   n_out[5]  = n_in[1];
        n_out[6]  = n_in[2];   n_out[7]  = n_in[3];
        n_out[8]  = n_in[7];   n_out[9]  = n_in[12];
        n_out[10] = n_in[13];  n_out[11] = n_in[4];
        n_out[12] = n_in[8];   n_out[13] = n_in[9];
        n_out[14] = n_in[10];  n_out[15] = n_in[11];
        for (int i = 0; i < 16; i++)
            permute_tweak[(15-i)*4 +: 4] = n_out[i];
    endfunction

    // Inverse tweak cell permutation h^-1
    function automatic [63:0] inv_permute_tweak(input [63:0] t);
        logic [3:0] n_in  [16];
        logic [3:0] n_out [16];
        for (int i = 0; i < 16; i++)
            n_in[i] = t[(15-i)*4 +: 4];
        n_out[0]  = n_in[4];   n_out[1]  = n_in[5];
        n_out[2]  = n_in[6];   n_out[3]  = n_in[7];
        n_out[4]  = n_in[11];  n_out[5]  = n_in[1];
        n_out[6]  = n_in[0];   n_out[7]  = n_in[8];
        n_out[8]  = n_in[12];  n_out[9]  = n_in[13];
        n_out[10] = n_in[14];  n_out[11] = n_in[15];
        n_out[12] = n_in[9];   n_out[13] = n_in[10];
        n_out[14] = n_in[2];   n_out[15] = n_in[3];
        for (int i = 0; i < 16; i++)
            inv_permute_tweak[(15-i)*4 +: 4] = n_out[i];
    endfunction

    // Per-cell 4-bit LFSR (spec section 2.4): maps nibble (b3,b2,b1,b0) to
    // (b0+b1, b3, b2, b1). Applied only to tweak cells {0,1,3,4,8,11,13} after the h
    // permutation -- every other cell is only permuted, never LFSR'd.
    function automatic [3:0] tweak_lfsr(input [3:0] x);
        tweak_lfsr = {x[0] ^ x[1], x[3:1]};
    endfunction
    function automatic [3:0] inv_tweak_lfsr(input [3:0] x);
        inv_tweak_lfsr = {x[2:0], x[3] ^ x[0]};
    endfunction

    function automatic logic is_lfsr_cell(input int idx);
        is_lfsr_cell = (idx == 0) || (idx == 1) || (idx == 3) || (idx == 4)
                     || (idx == 8) || (idx == 11) || (idx == 13);
    endfunction

    // Full forward tweak update: permute by h, then LFSR cells {0,1,3,4,8,11,13}.
    function automatic [63:0] update_tweak(input [63:0] t);
        logic [63:0] permuted;
        logic [3:0]  n [16];
        permuted = permute_tweak(t);
        for (int i = 0; i < 16; i++) begin
            n[i] = permuted[(15-i)*4 +: 4];
            if (is_lfsr_cell(i))
                n[i] = tweak_lfsr(n[i]);
        end
        for (int i = 0; i < 16; i++)
            update_tweak[(15-i)*4 +: 4] = n[i];
    endfunction

    // Full backward tweak update: inverse LFSR the same cells, then inverse-permute by h^-1.
    function automatic [63:0] inv_update_tweak(input [63:0] t);
        logic [3:0] n [16];
        for (int i = 0; i < 16; i++) begin
            n[i] = t[(15-i)*4 +: 4];
            if (is_lfsr_cell(i))
                n[i] = inv_tweak_lfsr(n[i]);
        end
        for (int i = 0; i < 16; i++)
            inv_update_tweak[(15-i)*4 +: 4] = n[i];
        inv_update_tweak = inv_permute_tweak(inv_update_tweak);
    endfunction

    // Round constants c0-c4 (spec Table 1) and alpha, added to every backward round
    // (encryption included, not decryption-only despite the name).
    localparam logic [63:0] RC0   = 64'h0000000000000000;
    localparam logic [63:0] RC1   = 64'h13198A2E03707344;
    localparam logic [63:0] RC2   = 64'hA4093822299F31D0;
    localparam logic [63:0] RC3   = 64'h082EFA98EC4E6C89;
    localparam logic [63:0] RC4   = 64'h452821E638D01377;
    localparam logic [63:0] ALPHA = 64'hC0AC29B7C97C50DD;

    // One step of the schedule (steps 1-13 as numbered in the header; any other step number is
    // the identity). A pure function of its inputs, so the hardware can chain it: the round
    // bodies are exactly the original one-round-per-cycle datapath. Returns {state, tweak}.
    function automatic [127:0] qstep(input [3:0] c, input [63:0] st, input [63:0] tk,
                                     input [63:0] k0, input [63:0] w0, input [63:0] w1);
        logic [63:0] ns, ntk, tmp, rc_sel;
        ns = st; ntk = tk; tmp = 64'b0; rc_sel = 64'b0;
        case (c)
            // Forward loop, i=0..4 (steps 1..5). i=0 (step 1) is a short round:
            // no ShuffleCells, no MixColumns -- just AddRoundTweakey then SubCells.
            4'd1, 4'd2, 4'd3, 4'd4, 4'd5: begin
                case (c)
                    4'd1: rc_sel = RC0;
                    4'd2: rc_sel = RC1;
                    4'd3: rc_sel = RC2;
                    4'd4: rc_sel = RC3;
                    default: rc_sel = RC4;
                endcase
                tmp = st ^ k0 ^ rc_sel ^ tk;
                if (c != 4'd1) begin
                    tmp = shuffle_cells(tmp);
                    tmp = mix_columns(tmp);
                end
                ns  = subcells(tmp);
                ntk = update_tweak(tk);
            end

            // Central construction (spec Figure 3, steps 7-9): no round constant, and the
            // tweak T is not updated across them -- only the r-round loops do that.
            4'd6: begin // R(IS, w1+T)
                tmp = st ^ w1 ^ tk;
                tmp = shuffle_cells(tmp);
                tmp = mix_columns(tmp);
                ns  = subcells(tmp);
            end
            4'd7: begin // Reflector: Shuffle -> Q(=M) -> AddTweakey(k1=k0) -> InvShuffle
                tmp = shuffle_cells(st);
                tmp = mix_columns(tmp);
                tmp = tmp ^ k0;
                ns  = inv_shuffle_cells(tmp);
            end
            4'd8: begin // Rbar(IS, w0+T) -- backward round, not forward (see header note)
                tmp = subcells(st);
                tmp = mix_columns(tmp);
                tmp = inv_shuffle_cells(tmp);
                ns  = tmp ^ w0 ^ tk;
            end

            // Backward loop, i=4..0 (steps 9..13). Tweak updates before AddRoundTweakey
            // (spec section 2.5). i=0 (step 13) is the short round.
            4'd9, 4'd10, 4'd11, 4'd12, 4'd13: begin
                case (c)
                    4'd9:  rc_sel = RC4;
                    4'd10: rc_sel = RC3;
                    4'd11: rc_sel = RC2;
                    4'd12: rc_sel = RC1;
                    default: rc_sel = RC0;
                endcase
                ntk = inv_update_tweak(tk);
                tmp = subcells(st);
                if (c != 4'd13) begin
                    tmp = mix_columns(tmp);
                    tmp = inv_shuffle_cells(tmp);
                end
                ns = tmp ^ k0 ^ rc_sel ^ ALPHA ^ ntk;
            end

            default: ;
        endcase
        qstep = {ns, ntk};
    endfunction

    logic [63:0] state_reg, tk_reg;
    logic [63:0] k0_reg, w0_reg, w1_reg;
    logic [3:0]  counter;      // the next step number to execute (2, 4, ..., 12)
    logic        running;

    // Two steps per cycle (perf C3). The start cycle does the whitening AND step 1 straight
    // from the operands; each running cycle then does steps c and c+1; on the cycle that does
    // steps 12-13 the final whitening is applied combinationally and `valid` pulses. 7 cycles
    // (1 start + 5 + 1 valid) instead of 15, constant for every input (no data-dependent
    // timing). Per-cycle depth is two rounds, well under the core's single-cycle critical path
    // (`make synth-top`). Bit-identical to the one-round-per-cycle schedule: same step
    // functions in the same order; the KAT (sim/verilator/kat/) checks it.
    logic [127:0] step_start, step_a, step_b;
    assign step_start = qstep(4'd1, plaintext ^ key[127:64], tweak,     // whitening + step 1
                              key[63:0], key[127:64], 64'b0);           // (step 1 never reads w1)
    assign step_a     = qstep(counter,         state_reg,       tk_reg,       k0_reg, w0_reg, w1_reg);
    assign step_b     = qstep(counter + 4'd1,  step_a[127:64],  step_a[63:0], k0_reg, w0_reg, w1_reg);

    always_ff @(posedge clk) begin
        if (reset) begin
            state_reg <= 64'b0;
            tk_reg    <= 64'b0;
            k0_reg    <= 64'b0;
            w0_reg    <= 64'b0;
            w1_reg    <= 64'b0;
            counter   <= 4'd0;
            running   <= 1'b0;
        end else if (start && !running) begin
            // Latch the keys and do whitening + step 1 in the same cycle.
            state_reg <= step_start[127:64];
            tk_reg    <= step_start[63:0];
            k0_reg    <= key[63:0];
            w0_reg    <= key[127:64];
            w1_reg    <= omega(key[127:64]);
            counter   <= 4'd2;
            running   <= 1'b1;
        end else if (running) begin
            if (counter == 4'd12) begin
                running <= 1'b0;
                counter <= 4'd0;
            end else begin
                state_reg <= step_b[127:64];
                tk_reg    <= step_b[63:0];
                counter   <= counter + 4'd2;
            end
        end
    end

    // Final whitening is combinational on the cycle that runs steps 12-13. The output comes
    // from its own copy of that step pair with the step numbers constant, so synthesis drops
    // the step-select muxes and round-constant decode from it: the AUT compare -> fault merge
    // path sits behind this (perf C7). Identical to step_b whenever valid (counter == 12).
    logic [127:0] fin_a, fin_b;
    assign fin_a  = qstep(4'd12, state_reg,      tk_reg,      k0_reg, w0_reg, w1_reg);
    assign fin_b  = qstep(4'd13, fin_a[127:64],  fin_a[63:0], k0_reg, w0_reg, w1_reg);
    assign valid  = running & (counter == 4'd12);
    assign busy   = running;
    assign result = valid ? (fin_b[127:64] ^ w1_reg) : 64'b0;

endmodule
