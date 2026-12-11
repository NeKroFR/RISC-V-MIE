// NP physical entries: 4, 8 or 16 (riscv_cpu rounds PMP_ENTRIES up; entries past
// PMP_ENTRIES arrive with a zero config byte, i.e. OFF). With NP = 4 this is the original
// 4-entry unit exactly (first_n reduces to the old first4 tree).
module pmp_unit #(
    parameter int NP = 4,
    parameter bit FETCH_HI = 1'b0   // a second fetch check (pc_hi), for compressed code
) (
    input  logic [8*NP-1:0] pmpcfg,  // pmpcfg0..3: one byte per entry
    input  logic [32*NP-1:0] pmpaddr_bus,   // pmpaddr0..NP-1, 32 bits each

    input  logic [1:0]  priv_mode,  // 2'b11 = M, 2'b00 = U: instruction fetch
    input  logic [1:0]  data_priv,  // loads and stores (priv_mode, or MPP under mstatus.MPRV)

    // Instruction fetch check
    input  logic [31:0] pc,
    // With FETCH_HI: the word holding a straddling 32-bit instruction's high half (pc + 2).
    // The caller uses pmp_instr_fault_hi only for such an instruction.
    input  logic [31:0] pc_hi,

    // Data access check
    input  logic [31:0] data_addr,
    input  logic        data_read,
    input  logic        data_write,
    // A read-modify-write (AMO), driven with data_write alone: the access also needs R, and
    // a missing R is reported as a store denial (cause 7, or 26 when the overlays cause it),
    // as the A extension requires. 0 without A.
    input  logic        data_rmw,

    // APRR: per-entry AND-mask, 3 bits {X,W,R} per entry (R=bit0,W=bit1,X=bit2), applied
    // to the matched entry only. All-1s (reset) = no tightening.
    input  logic [3*NP-1:0] aprr_mask,

    // SPRR: 8-entry {X,W,R} LUT indexed by the matched entry's raw RWX code, applied
    // before the APRR mask (PMP match -> SPRR remap -> APRR mask -> compare).
    // sprr_en=0 (reset) is an identity remap.
    input  logic [23:0] sprr_lut,
    input  logic         sprr_en,

    output logic        pmp_instr_fault,
    output logic        pmp_instr_fault_hi,   // the same check at pc_hi (0 without FETCH_HI)
    output logic        pmp_load_fault,
    output logic        pmp_store_fault,
    output logic        perm_overlay,   // load/store denial caused by sprr_lut and/or aprr_mask
    output logic        pmp_data_fault, // pmp_load_fault | pmp_store_fault, built directly (perf C11)
    output logic        load_overlay,   // pmp_load_fault  & ~raw load fault, built directly (perf C13)
    output logic        store_overlay   // pmp_store_fault & ~raw store fault
);

    localparam [1:0] TOR   = 2'b01;
    localparam [1:0] NA4   = 2'b10;
    localparam [1:0] NAPOT = 2'b11;
    localparam int   EW    = $clog2(NP);   // entry index width

    logic [31:0] pmpaddr [NP];
    for (genvar k = 0; k < NP; k++) begin : g_addr
        assign pmpaddr[k] = pmpaddr_bus[32*k +: 32];
    end

    // Per-entry config fields
    logic [7:0] cfg [NP];
    logic       L   [NP];
    logic [1:0] A   [NP];
    logic       X   [NP];
    logic       W   [NP];
    logic       R   [NP];

    // Address match results
    logic instr_match [NP];
    logic data_match  [NP];

    // TOR lower bounds (entry 0 = 0, entry i = pmpaddr[i-1])
    logic [29:0] tor_lower [NP];

    // NAPOT masks
    logic [29:0] napot_mask [NP];

    genvar i;
    generate
        for (i = 0; i < NP; i++) begin : pmp_entry
            assign cfg[i] = pmpcfg[i*8 +: 8];
            assign L[i]   = cfg[i][7];
            assign A[i]   = cfg[i][4:3];
            assign X[i]   = cfg[i][2];
            assign W[i]   = cfg[i][1];
            assign R[i]   = cfg[i][0];

            if (i == 0) begin : tor_base
                assign tor_lower[0] = 30'd0;
            end else begin : tor_prev
                assign tor_lower[i] = pmpaddr[i-1][29:0];
            end

            assign napot_mask[i] = ~(pmpaddr[i][29:0] ^ (pmpaddr[i][29:0] + 30'd1));
        end
    endgenerate

    // Address matching
    always_comb begin
        for (int j = 0; j < NP; j++) begin
            case (A[j])
                TOR: begin
                    instr_match[j] = (pc[31:2] >= tor_lower[j]) && (pc[31:2] < pmpaddr[j][29:0]);
                    data_match[j]  = (data_addr[31:2] >= tor_lower[j]) && (data_addr[31:2] < pmpaddr[j][29:0]);
                end
                NA4: begin
                    instr_match[j] = (pc[31:2] == pmpaddr[j][29:0]);
                    data_match[j]  = (data_addr[31:2] == pmpaddr[j][29:0]);
                end
                NAPOT: begin
                    instr_match[j] = ((pc[31:2] ^ pmpaddr[j][29:0]) & napot_mask[j]) == 30'd0;
                    data_match[j]  = ((data_addr[31:2] ^ pmpaddr[j][29:0]) & napot_mask[j]) == 30'd0;
                end
                default: begin // OFF
                    instr_match[j] = 1'b0;
                    data_match[j]  = 1'b0;
                end
            endcase
        end
    end

    // Any entry active? If no entries configured, U-mode is unrestricted (backward compat)
    logic any_active;
    always_comb begin
        any_active = 1'b0;
        for (int j = 0; j < NP; j++) any_active = any_active | (A[j] != 2'b00);
    end

    // Priority encoder: first matching entry wins
    logic       instr_found, data_found;
    logic       instr_r, instr_w, instr_x, instr_l;
    logic       data_r, data_w, data_x, data_l;
    logic [EW-1:0] instr_entry, data_entry;

    always_comb begin
        instr_found = 1'b0;
        data_found  = 1'b0;
        instr_r = 1'b0; instr_w = 1'b0; instr_x = 1'b0; instr_l = 1'b0;
        data_r  = 1'b0; data_w  = 1'b0; data_x  = 1'b0; data_l  = 1'b0;
        instr_entry = '0; data_entry = '0;

        for (int j = 0; j < NP; j++) begin
            if (!instr_found && instr_match[j]) begin
                instr_found = 1'b1;
                instr_r = R[j]; instr_w = W[j]; instr_x = X[j]; instr_l = L[j];
                instr_entry = j[EW-1:0];
            end
            if (!data_found && data_match[j]) begin
                data_found = 1'b1;
                data_r = R[j]; data_w = W[j]; data_x = X[j]; data_l = L[j];
                data_entry = j[EW-1:0];
            end
        end
    end

    // SPRR: remap the matched entry's raw {X,W,R} code through the 8-entry LUT.
    logic [2:0] instr_raw_code, data_raw_code;
    logic [2:0] instr_remapped, data_remapped;
    assign instr_raw_code = {instr_x, instr_w, instr_r};
    assign data_raw_code  = {data_x,  data_w,  data_r};
    // The LUT output is AND-ed with the raw code so a remap can only ever DROP permission
    // bits, never grant them (audit F2). Without this a remap could turn a locked read-only
    // PMP entry writable -- SPRR would amplify authority past a PMP lock, the opposite of its
    // intended role. remapped ⊆ raw is now an invariant (asserted below).
    assign instr_remapped = sprr_en ? (sprr_lut[instr_raw_code*3 +: 3] & instr_raw_code) : instr_raw_code;
    assign data_remapped  = sprr_en ? (sprr_lut[data_raw_code*3 +: 3]  & data_raw_code)  : data_raw_code;

    // APRR: 3-bit {X,W,R} mask slice for whichever entry actually matched, applied to
    // the (possibly SPRR-remapped) code.
    logic [2:0] instr_mask, data_mask;
    assign instr_mask = aprr_mask[instr_entry*3 +: 3];
    assign data_mask  = aprr_mask[data_entry*3 +: 3];
    logic instr_x_eff, data_r_eff, data_w_eff;
    assign instr_x_eff = instr_remapped[2] & instr_mask[2];
    assign data_r_eff  = data_remapped[0]  & data_mask[0];
    assign data_w_eff  = data_remapped[1]  & data_mask[1];

    // Instruction fetch permission check. SPRR remap then APRR mask gate the effective X;
    // reset values (sprr_en=0, aprr_mask=all-1s) reproduce plain PMP exactly. Overlay denial
    // here still reports cause 1, not 26 (see riscv_cpu.sv) -- fetch faults aren't split into
    // a separate overlay cause. The select-then-remap form below is the reference; the
    // synthesized check is pmp_instr_fault further down (perf C12, same restructure as the
    // data side): it feeds every exception, so its ~31 levels from the pc register sat on the
    // critical path through the early fault tiers.
    logic ref_instr_fault;
    always_comb begin
        if (instr_found) begin
            if (priv_mode == 2'b11)
                ref_instr_fault = instr_l & ~instr_x_eff;
            else
                ref_instr_fault = ~instr_x_eff;
        end else begin
            // No match: deny U-mode only if PMP is active
            ref_instr_fault = (priv_mode == 2'b00) & any_active;
        end
    end

    // Data permission check, timing-restructured (perf C2). SPRR remap and APRR mask depend
    // only on CSR state, never on the address, so they are applied PER ENTRY in parallel with
    // address generation: each entry's load/store denial (with overlays: *_fault_ent; raw
    // PMP only: *_raw_ent) is ready long before the address is. The address then only drives
    // match -> first-match mux tree (perf C11), instead of match -> priority select ->
    // SPRR LUT -> APRR mask -> compare in series. Same function as the selected-entry form
    // (kept below as ref_* and asserted equal; `make equiv` proves it against the original).
    // M-mode is bound only by locked entries; U-mode by every matched entry. Fetch checks use
    // the current mode, loads and stores data_priv (they differ only under mstatus.MPRV).
    logic       m_mode, m_mode_d;
    logic [2:0] ent_code   [NP];
    logic [2:0] ent_remap  [NP];
    logic       ld_fault_ent [NP], st_fault_ent [NP], ld_raw_ent [NP], st_raw_ent [NP];
    logic       x_fault_ent  [NP];
    assign m_mode   = (priv_mode == 2'b11);
    assign m_mode_d = (data_priv == 2'b11);
    generate
        for (i = 0; i < NP; i++) begin : pmp_data_perm
            assign ent_code[i]     = {X[i], W[i], R[i]};
            assign ent_remap[i]    = sprr_en ? (sprr_lut[ent_code[i]*3 +: 3] & ent_code[i]) : ent_code[i];
            assign ld_raw_ent[i]   = (L[i] | ~m_mode_d) & ~R[i];
            assign st_raw_ent[i]   = (L[i] | ~m_mode_d) & ~W[i];
            assign ld_fault_ent[i] = (L[i] | ~m_mode_d) & ~(ent_remap[i][0] & aprr_mask[i*3]);
            assign st_fault_ent[i] = (L[i] | ~m_mode_d) & ~(ent_remap[i][1] & aprr_mask[i*3 + 1]);
            assign x_fault_ent[i]  = (L[i] | ~m_mode) & ~(ent_remap[i][2] & aprr_mask[i*3 + 2]);
        end
    endgenerate
    // First-match select as a balanced mux tree over the (late) match bits, with the
    // per-entry values (early: CSR state + read/write) as data (perf C11): log2(NP) levels
    // after the matches instead of one-hot select -> AND -> wide OR. vn = the no-match value
    // (deny U-mode only if PMP is active). Heap layout: leaf NP+j is entry j, node n pairs
    // 2n and 2n+1 (found = either, value = the left one's if it matched); the root's two
    // halves pick left, else right, else vn. For NP = 4 that is exactly the original first4:
    //   (m0 | m1) ? (m0 ? v0 : v1) : ((m2 | m3) ? (m2 ? v2 : v3) : vn)
    function automatic logic first_n(input logic [NP-1:0] m, input logic [NP-1:0] v,
                                     input logic vn);
        logic [2*NP-1:0] f, x;
        f = {m, {NP{1'b0}}};
        x = {v, {NP{1'b0}}};
        for (int n = NP - 1; n >= 2; n--) begin
            f[n] = f[2*n] | f[2*n + 1];
            x[n] = f[2*n] ? x[2*n] : x[2*n + 1];
        end
        first_n = f[2] ? x[2] : (f[3] ? x[3] : vn);
    endfunction
    logic u_nomatch, u_nomatch_d;
    assign u_nomatch   = (priv_mode == 2'b00) & any_active;
    assign u_nomatch_d = (data_priv == 2'b00) & any_active;

    // Packed per-entry vectors for the selects.
    logic [NP-1:0] im, dm, xf, ldv, stv, dfv, lov, sov, lrv, srv;
    generate
        for (i = 0; i < NP; i++) begin : pmp_vec
            assign im[i]  = instr_match[i];
            assign dm[i]  = data_match[i];
            assign xf[i]  = x_fault_ent[i];
            assign ldv[i] = data_read  & ld_fault_ent[i];
            // A store's denial; an AMO's also counts a missing R (data_rmw).
            assign stv[i] = data_write & (st_fault_ent[i] | (data_rmw & ld_fault_ent[i]));
            assign dfv[i] = (data_read & ld_fault_ent[i])
                          | (data_write & (st_fault_ent[i] | (data_rmw & ld_fault_ent[i])));
            assign lov[i] = data_read  & ld_fault_ent[i] & ~ld_raw_ent[i];
            assign sov[i] = data_write & (st_fault_ent[i] | (data_rmw & ld_fault_ent[i]))
                                       & ~(st_raw_ent[i] | (data_rmw & ld_raw_ent[i]));
            assign lrv[i] = data_read  & ld_raw_ent[i];
            assign srv[i] = data_write & (st_raw_ent[i] | (data_rmw & ld_raw_ent[i]));
        end
    endgenerate

    // Fetch (perf C12): per-entry X denial from CSR state, first-match mux tree on the pc.
    assign pmp_instr_fault = first_n(im, xf, u_nomatch);

    // The high half of a straddling instruction: the same per-entry X denials, matched at
    // pc_hi. PMP's grain is 4 bytes, so the two words are the only places a fetch can differ.
    if (FETCH_HI) begin : g_fetch_hi
        logic [NP-1:0] im_hi;
        always_comb begin
            for (int j = 0; j < NP; j++) begin
                case (A[j])
                    TOR:     im_hi[j] = (pc_hi[31:2] >= tor_lower[j]) && (pc_hi[31:2] < pmpaddr[j][29:0]);
                    NA4:     im_hi[j] = (pc_hi[31:2] == pmpaddr[j][29:0]);
                    NAPOT:   im_hi[j] = ((pc_hi[31:2] ^ pmpaddr[j][29:0]) & napot_mask[j]) == 30'd0;
                    default: im_hi[j] = 1'b0;
                endcase
            end
        end
        assign pmp_instr_fault_hi = first_n(im_hi, xf, u_nomatch);
    end else begin : g_no_fetch_hi
        assign pmp_instr_fault_hi = 1'b0;
    end

    logic raw_load_fault, raw_store_fault;
    assign pmp_load_fault  = first_n(dm, ldv, data_read & u_nomatch_d);
    assign pmp_store_fault = first_n(dm, stv, data_write & u_nomatch_d);
    assign pmp_data_fault  = first_n(dm, dfv, (data_read | data_write) & u_nomatch_d);
    // Overlay-caused denials (cause 26 rather than 5/7), per entry from CSR state, through the
    // same first-match tree (perf C13). A no-match denial is always raw PMP.
    assign load_overlay    = first_n(dm, lov, 1'b0);
    assign store_overlay   = first_n(dm, sov, 1'b0);
    assign raw_load_fault  = first_n(dm, lrv, data_read & u_nomatch_d);
    assign raw_store_fault = first_n(dm, srv, data_write & u_nomatch_d);

    // Reference: the original selected-entry formulation (match -> priority select -> SPRR ->
    // APRR -> compare), the readable spec of the data check. Feeds only the asserts below, so
    // synthesis drops it; simulation checks the fast path against it on every input change.
    logic ref_load_fault, ref_store_fault, ref_raw_load_fault, ref_raw_store_fault;
    always_comb begin
        if (data_found) begin
            if (data_priv == 2'b11) begin
                ref_raw_load_fault  = data_read  & data_l & ~data_r;
                ref_load_fault      = data_read  & data_l & ~data_r_eff;
                ref_raw_store_fault = data_write & data_l & ~(data_w & (data_r | ~data_rmw));
                ref_store_fault     = data_write & data_l & ~(data_w_eff & (data_r_eff | ~data_rmw));
            end else begin
                ref_raw_load_fault  = data_read  & ~data_r;
                ref_load_fault      = data_read  & ~data_r_eff;
                ref_raw_store_fault = data_write & ~(data_w & (data_r | ~data_rmw));
                ref_store_fault     = data_write & ~(data_w_eff & (data_r_eff | ~data_rmw));
            end
        end else begin
            ref_raw_load_fault  = data_read  & (data_priv == 2'b00) & any_active;
            ref_load_fault      = ref_raw_load_fault;
            ref_raw_store_fault = data_write & (data_priv == 2'b00) & any_active;
            ref_store_fault     = ref_raw_store_fault;
        end
    end

    // True exactly when SPRR's remap and/or APRR's mask is the reason for a load/store
    // denial that raw PMP permissions alone would have allowed.
    assign perm_overlay = (pmp_load_fault & ~raw_load_fault) | (pmp_store_fault & ~raw_store_fault);

    // SVA (Phase V.2). This module has no clock (purely combinational), so these are
    // immediate assertions inside an always_comb -- checked on every input change.
    always_comb begin
        // SPRR's remap can only drop permission bits, never grant them (audit F2):
        // remapped ⊆ raw for both the data and fetch paths.
        assert ((data_remapped  & ~data_raw_code)  == 3'b0);
        assert ((instr_remapped & ~instr_raw_code) == 3'b0);
        // APRR only ever subtracts from what SPRR already remapped -- never adds a bit.
        assert (!data_r_eff  || data_remapped[0]);
        assert (!data_w_eff  || data_remapped[1]);
        assert (!instr_x_eff || instr_remapped[2]);
        // perm_overlay only fires alongside an actual final denial, and only when raw
        // PMP permissions alone would not have denied it.
        assert (!perm_overlay || pmp_load_fault || pmp_store_fault);
        assert (!(perm_overlay & pmp_load_fault)  || !raw_load_fault);
        assert (!(perm_overlay & pmp_store_fault) || !raw_store_fault);
        // perf C2: the per-entry fast path equals the selected-entry reference exactly.
        assert (pmp_load_fault  == ref_load_fault);
        assert (pmp_store_fault == ref_store_fault);
        assert (raw_load_fault  == ref_raw_load_fault);
        assert (raw_store_fault == ref_raw_store_fault);
        assert (pmp_data_fault  == (pmp_load_fault | pmp_store_fault));   // perf C11
        assert (pmp_instr_fault == ref_instr_fault);                       // perf C12
        assert (load_overlay  == (pmp_load_fault  & ~raw_load_fault));      // perf C13
        assert (store_overlay == (pmp_store_fault & ~raw_store_fault));
    end

endmodule
