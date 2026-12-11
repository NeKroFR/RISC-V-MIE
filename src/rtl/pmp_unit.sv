module pmp_unit (
    input  logic [31:0] pmpcfg0,
    input  logic [31:0] pmpaddr [4],

    input  logic [1:0]  priv_mode,  // 2'b11 = M, 2'b00 = U: instruction fetch
    input  logic [1:0]  data_priv,  // loads and stores (priv_mode, or MPP under mstatus.MPRV)

    // Instruction fetch check
    input  logic [31:0] pc,

    // Data access check
    input  logic [31:0] data_addr,
    input  logic        data_read,
    input  logic        data_write,

    // APRR: per-entry AND-mask, 3 bits {X,W,R} per entry (R=bit0,W=bit1,X=bit2), applied
    // to the matched entry only. All-1s (reset) = no tightening.
    input  logic [11:0] aprr_mask,

    // SPRR: 8-entry {X,W,R} LUT indexed by the matched entry's raw RWX code, applied
    // before the APRR mask (PMP match -> SPRR remap -> APRR mask -> compare).
    // sprr_en=0 (reset) is an identity remap.
    input  logic [23:0] sprr_lut,
    input  logic         sprr_en,

    output logic        pmp_instr_fault,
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

    // Per-entry config fields
    logic [7:0] cfg [4];
    logic       L   [4];
    logic [1:0] A   [4];
    logic       X   [4];
    logic       W   [4];
    logic       R   [4];

    // Address match results
    logic instr_match [4];
    logic data_match  [4];

    // TOR lower bounds (entry 0 = 0, entry i = pmpaddr[i-1])
    logic [29:0] tor_lower [4];

    // NAPOT masks
    logic [29:0] napot_mask [4];

    genvar i;
    generate
        for (i = 0; i < 4; i++) begin : pmp_entry
            assign cfg[i] = pmpcfg0[i*8 +: 8];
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
        for (int j = 0; j < 4; j++) begin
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
    assign any_active = (A[0] != 2'b00) | (A[1] != 2'b00) | (A[2] != 2'b00) | (A[3] != 2'b00);

    // Priority encoder: first matching entry wins
    logic       instr_found, data_found;
    logic       instr_r, instr_w, instr_x, instr_l;
    logic       data_r, data_w, data_x, data_l;
    logic [1:0] instr_entry, data_entry;

    always_comb begin
        instr_found = 1'b0;
        data_found  = 1'b0;
        instr_r = 1'b0; instr_w = 1'b0; instr_x = 1'b0; instr_l = 1'b0;
        data_r  = 1'b0; data_w  = 1'b0; data_x  = 1'b0; data_l  = 1'b0;
        instr_entry = 2'b00; data_entry = 2'b00;

        for (int j = 0; j < 4; j++) begin
            if (!instr_found && instr_match[j]) begin
                instr_found = 1'b1;
                instr_r = R[j]; instr_w = W[j]; instr_x = X[j]; instr_l = L[j];
                instr_entry = j[1:0];
            end
            if (!data_found && data_match[j]) begin
                data_found = 1'b1;
                data_r = R[j]; data_w = W[j]; data_x = X[j]; data_l = L[j];
                data_entry = j[1:0];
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
    logic [2:0] ent_code   [4];
    logic [2:0] ent_remap  [4];
    logic       ld_fault_ent [4], st_fault_ent [4], ld_raw_ent [4], st_raw_ent [4];
    logic       x_fault_ent  [4];
    assign m_mode   = (priv_mode == 2'b11);
    assign m_mode_d = (data_priv == 2'b11);
    generate
        for (i = 0; i < 4; i++) begin : pmp_data_perm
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
    // per-entry values (early: CSR state + read/write) as data (perf C11): ~3 levels after
    // the matches instead of one-hot select -> AND -> 5-way OR. vn = the no-match value
    // (deny U-mode only if PMP is active).
    function automatic logic first4(input logic m0, input logic m1, input logic m2, input logic m3,
                                    input logic v0, input logic v1, input logic v2, input logic v3,
                                    input logic vn);
        first4 = (m0 | m1) ? (m0 ? v0 : v1) : ((m2 | m3) ? (m2 ? v2 : v3) : vn);
    endfunction
    logic u_nomatch, u_nomatch_d;
    assign u_nomatch   = (priv_mode == 2'b00) & any_active;
    assign u_nomatch_d = (data_priv == 2'b00) & any_active;

    // Fetch (perf C12): per-entry X denial from CSR state, first-match mux tree on the pc.
    assign pmp_instr_fault = first4(instr_match[0], instr_match[1], instr_match[2], instr_match[3],
                                    x_fault_ent[0], x_fault_ent[1], x_fault_ent[2], x_fault_ent[3],
                                    u_nomatch);

    logic raw_load_fault, raw_store_fault;
    assign pmp_load_fault  = first4(data_match[0], data_match[1], data_match[2], data_match[3],
                                    data_read & ld_fault_ent[0], data_read & ld_fault_ent[1],
                                    data_read & ld_fault_ent[2], data_read & ld_fault_ent[3],
                                    data_read & u_nomatch_d);
    assign pmp_store_fault = first4(data_match[0], data_match[1], data_match[2], data_match[3],
                                    data_write & st_fault_ent[0], data_write & st_fault_ent[1],
                                    data_write & st_fault_ent[2], data_write & st_fault_ent[3],
                                    data_write & u_nomatch_d);
    assign pmp_data_fault  = first4(data_match[0], data_match[1], data_match[2], data_match[3],
                                    (data_read & ld_fault_ent[0]) | (data_write & st_fault_ent[0]),
                                    (data_read & ld_fault_ent[1]) | (data_write & st_fault_ent[1]),
                                    (data_read & ld_fault_ent[2]) | (data_write & st_fault_ent[2]),
                                    (data_read & ld_fault_ent[3]) | (data_write & st_fault_ent[3]),
                                    (data_read | data_write) & u_nomatch_d);
    // Overlay-caused denials (cause 26 rather than 5/7), per entry from CSR state, through the
    // same first-match tree (perf C13). A no-match denial is always raw PMP.
    assign load_overlay    = first4(data_match[0], data_match[1], data_match[2], data_match[3],
                                    data_read  & ld_fault_ent[0] & ~ld_raw_ent[0],
                                    data_read  & ld_fault_ent[1] & ~ld_raw_ent[1],
                                    data_read  & ld_fault_ent[2] & ~ld_raw_ent[2],
                                    data_read  & ld_fault_ent[3] & ~ld_raw_ent[3], 1'b0);
    assign store_overlay   = first4(data_match[0], data_match[1], data_match[2], data_match[3],
                                    data_write & st_fault_ent[0] & ~st_raw_ent[0],
                                    data_write & st_fault_ent[1] & ~st_raw_ent[1],
                                    data_write & st_fault_ent[2] & ~st_raw_ent[2],
                                    data_write & st_fault_ent[3] & ~st_raw_ent[3], 1'b0);
    assign raw_load_fault  = first4(data_match[0], data_match[1], data_match[2], data_match[3],
                                    data_read & ld_raw_ent[0], data_read & ld_raw_ent[1],
                                    data_read & ld_raw_ent[2], data_read & ld_raw_ent[3],
                                    data_read & u_nomatch_d);
    assign raw_store_fault = first4(data_match[0], data_match[1], data_match[2], data_match[3],
                                    data_write & st_raw_ent[0], data_write & st_raw_ent[1],
                                    data_write & st_raw_ent[2], data_write & st_raw_ent[3],
                                    data_write & u_nomatch_d);

    // Reference: the original selected-entry formulation (match -> priority select -> SPRR ->
    // APRR -> compare), the readable spec of the data check. Feeds only the asserts below, so
    // synthesis drops it; simulation checks the fast path against it on every input change.
    logic ref_load_fault, ref_store_fault, ref_raw_load_fault, ref_raw_store_fault;
    always_comb begin
        if (data_found) begin
            if (data_priv == 2'b11) begin
                ref_raw_load_fault  = data_read  & data_l & ~data_r;
                ref_load_fault      = data_read  & data_l & ~data_r_eff;
                ref_raw_store_fault = data_write & data_l & ~data_w;
                ref_store_fault     = data_write & data_l & ~data_w_eff;
            end else begin
                ref_raw_load_fault  = data_read  & ~data_r;
                ref_load_fault      = data_read  & ~data_r_eff;
                ref_raw_store_fault = data_write & ~data_w;
                ref_store_fault     = data_write & ~data_w_eff;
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
