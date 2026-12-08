module csr_unit
    import mie_pkg::*;
(
    input  logic        clk,
    input  logic        reset,
    input  logic        stall,      // pipeline frozen (PAC/AUT); trap state must not move
    input  logic [31:0] pc_current,
    input  logic [31:0] pc_plus4,   // for gxf_ret's genter save (a call gate returns past itself, unlike a trap)
    input  logic [4:0]  trap_cause,
    input  logic        exc_valid,  // an exception fired (cause 0 is valid, so can't test trap_cause!=0)
    input  logic [31:0] trap_val,
    input  logic        is_mret,
    input  logic        is_genter,
    input  logic        is_gexit,
    input  logic        is_gret,
    output logic        trap_taken,
    output logic [31:0] trap_pc,
    // trap_pc split by arrival time (perf C1), so riscv_cpu can make the late exc_valid the
    // LAST select into pc_next: exc_pc is the exception vector (from registers only),
    // ret_taken/ret_pc the non-exception redirects (mret/genter/gexit/gret, from decode).
    output logic [31:0] exc_pc,
    output logic        ret_taken,
    output logic [31:0] ret_pc,

    input  logic        csr_req,    // is_csr & ~stall; trap gating (-> csr_write) is done here
    input  logic [11:0] csr_addr,
    input  logic [31:0] csr_wdata,
    input  logic [2:0]  csr_op,     // funct3
    output logic [31:0] csr_rdata,

    output logic [1:0]  priv_mode,  // 11=M, 00=U

    output logic [31:0] pmpcfg0_out,
    output logic [31:0] pmpaddr_out [4],

    output logic [127:0] pac_ia_key_out,
    output logic [127:0] pac_da_key_out,

    output logic [31:0] ktrr_base_out,
    output logic [31:0] ktrr_limit_out,
    output logic        ktrr_locked_out,

    // APRR (Phase 3)
    output logic [31:0] aprr_out,

    // SPRR (Phase 4)
    output logic [31:0] sprr_out,

    // GXF (Phase 5 / Phase 6)
    output logic        gxf_g_out,
    output logic        gxf_gt_out,      // guarded-trap-active (Phase 6)
    output logic        gxf_protect_out,

    // MTE (Phase 1)
    output logic [31:0] mte_ctrl_out,
    output logic [31:0] mte_seed_out,
    output logic         mte_seed_we,     // pulses when software writes mte_seed
    input  logic         tag_async_set,   // from mte_unit: latch a new async fault
    input  logic         tag_is_store,
    input  logic [31:0]  tag_fault_addr
);

    logic [31:0] mstatus;   // MIE[3], MPIE[7], MPP[12:11]
    logic [31:0] mtvec;
    logic [31:0] mscratch;
    logic [31:0] mepc;
    logic [31:0] mcause;
    logic [31:0] mtval;

    logic [31:0] pmpcfg0;
    logic [31:0] pmpaddr [4];

    // PAC keys: 128 bits each, split across 4 CSRs
    // k0 = {[1],[0]} (core key), w0 = {[3],[2]} (whitening key)
    logic [31:0] pac_ia_key [4]; // 0x7C0–0x7C3
    logic [31:0] pac_da_key [4]; // 0x7C4–0x7C7

    // KTRR (Kernel Text Read-Only Region)
    logic [31:0] ktrr_base;     // 0x7C8
    logic [31:0] ktrr_limit;    // 0x7C9
    logic        ktrr_locked;   // 0x7CA bit 0

    // APRR (Phase 3): b[11:0] = 4 entries x {X,W,R} at [3i+2:3i], b31 LOCK
    logic [31:0] aprr;          // 0x7CF
    assign aprr_out = aprr;

    // SPRR (Phase 4): b[23:0] = 8-entry {X,W,R} LUT at [3c+2:3c], b30 LOCK, b31 EN
    logic [31:0] sprr;          // 0x7D0
    assign sprr_out = sprr;
    localparam [31:0] SPRR_RESET = {8'b0, 24'b111_110_101_100_011_010_001_000}; // identity LUT, LOCK=0, EN=0

    // GXF (Phase 5): G is internal state (not a bare CSR -- mirrored read-only as
    // gxf_ctrl bit 0). mstatus[13] (was MPG) is retired by Phase 6 -- guarded
    // exceptions self-handle, so MRET no longer restores G; the bit reads 0 (WPRI).
    logic        G;
    logic [31:0] gxf_vec;    // 0x7D1: guarded entry vector, frozen once gxf_protect is set
    logic [31:0] gxf_ret;    // 0x7D2: {PC[31:2], priv} saved by genter, restored by gexit (HW-only)
    logic        gxf_protect;      // gxf_ctrl bit1, write-once
    logic        gxf_trap_in_guard; // gxf_ctrl bit2, sticky (set on any trap taken while G=1)
    // GXF guarded exceptions (Phase 6): a trap while G=1 vectors to gxf_tvec, staying
    // guarded, with its own EPC/cause/tval; GT bars nesting and gates gret.
    logic        GT;         // guarded-trap-active (gxf_ctrl bit3, read-only)
    logic [31:0] gxf_tvec;   // 0x7D4: guarded trap vector, frozen once gxf_protect is set
    logic [31:0] gxf_epc;    // 0x7D5: guarded exception PC (HW-written, guarded-writable for skip)
    logic [31:0] gxf_cause;  // 0x7D6: guarded exception cause (HW-written, SW read-only)
    logic [31:0] gxf_tval;   // 0x7D7: guarded exception value (HW-written, SW read-only)
    assign gxf_g_out       = G;
    assign gxf_gt_out      = GT;
    assign gxf_protect_out = gxf_protect;

    // MTE (Memory Tagging, Phase 1)
    logic [31:0] mte_ctrl;      // 0x7CB: b0 EN, b1 SYNC, b2 STRICT, b3 STG_EN
    logic [31:0] mte_seed;      // 0x7CC: LFSR reseed value, reset=1
    logic [1:0]  mte_status;    // 0x7CD: b0 sticky fault, b1 was-store (HW-set, SW clear-only)
    logic [31:0] mte_fault_addr; // 0x7CE: first async-faulting stripped addr

    assign pmpcfg0_out = pmpcfg0;
    assign pmpaddr_out = pmpaddr;
    assign pac_ia_key_out = {pac_ia_key[3], pac_ia_key[2], pac_ia_key[1], pac_ia_key[0]};
    assign pac_da_key_out = {pac_da_key[3], pac_da_key[2], pac_da_key[1], pac_da_key[0]};
    assign ktrr_base_out  = ktrr_base;
    assign ktrr_limit_out = ktrr_limit;
    assign ktrr_locked_out = ktrr_locked;
    assign mte_ctrl_out   = mte_ctrl;
    assign mte_seed_out   = mte_seed;
    // A CSR write commits only if the instruction doesn't trap (perf C1: the late trap_taken is
    // applied here, not upstream, so only this out-of-chain consumer waits for it).
    logic csr_write;
    assign csr_write      = csr_req & ~trap_taken;
    assign mte_seed_we    = csr_write & (csr_addr == CSR_MTE_SEED);

    localparam [31:0] MTVEC_RESET = 32'h00000100;

    // CSR read
    always_comb begin
        case (csr_addr)
            12'h300: csr_rdata = mstatus;
            12'h305: csr_rdata = mtvec;
            12'h340: csr_rdata = mscratch;
            12'h341: csr_rdata = mepc;
            12'h342: csr_rdata = mcause;
            12'h343: csr_rdata = mtval;
            12'h3A0: csr_rdata = pmpcfg0;
            12'h3B0: csr_rdata = pmpaddr[0];
            12'h3B1: csr_rdata = pmpaddr[1];
            12'h3B2: csr_rdata = pmpaddr[2];
            12'h3B3: csr_rdata = pmpaddr[3];
            12'h7C0: csr_rdata = pac_ia_key[0];
            12'h7C1: csr_rdata = pac_ia_key[1];
            12'h7C2: csr_rdata = pac_ia_key[2];
            12'h7C3: csr_rdata = pac_ia_key[3];
            12'h7C4: csr_rdata = pac_da_key[0];
            12'h7C5: csr_rdata = pac_da_key[1];
            12'h7C6: csr_rdata = pac_da_key[2];
            12'h7C7: csr_rdata = pac_da_key[3];
            12'h7C8: csr_rdata = ktrr_base;
            12'h7C9: csr_rdata = ktrr_limit;
            12'h7CA: csr_rdata = {31'b0, ktrr_locked};
            CSR_APRR:           csr_rdata = aprr;
            CSR_SPRR:           csr_rdata = sprr;
            CSR_MTE_CTRL:       csr_rdata = mte_ctrl;
            CSR_MTE_SEED:       csr_rdata = mte_seed;
            CSR_MTE_STATUS:     csr_rdata = {30'b0, mte_status};
            CSR_MTE_FAULT_ADDR: csr_rdata = mte_fault_addr;
            CSR_GXF_VEC:  csr_rdata = gxf_vec;
            CSR_GXF_RET:  csr_rdata = gxf_ret;
            CSR_GXF_CTRL: csr_rdata = {28'b0, GT, gxf_trap_in_guard, gxf_protect, G};
            CSR_GXF_TVEC:  csr_rdata = gxf_tvec;
            CSR_GXF_EPC:   csr_rdata = gxf_epc;
            CSR_GXF_CAUSE: csr_rdata = gxf_cause;
            CSR_GXF_TVAL:  csr_rdata = gxf_tval;
            default: csr_rdata = 32'b0;
        endcase
    end

    // Read-modify-write logic for CSRRW/CSRRS/CSRRC
    logic [31:0] csr_new_val;
    always_comb begin
        case (csr_op[1:0])
            2'b01: csr_new_val = csr_wdata;              // CSRRW
            2'b10: csr_new_val = csr_rdata | csr_wdata;  // CSRRS
            2'b11: csr_new_val = csr_rdata & ~csr_wdata; // CSRRC
            default: csr_new_val = csr_rdata;
        endcase
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            mstatus   <= 32'b0;
            mtvec     <= MTVEC_RESET;
            mscratch  <= 32'b0;
            mepc      <= 32'b0;
            mcause    <= 32'b0;
            mtval     <= 32'b0;
            pmpcfg0   <= 32'b0;
            pmpaddr[0] <= 32'b0;
            pmpaddr[1] <= 32'b0;
            pmpaddr[2] <= 32'b0;
            pmpaddr[3] <= 32'b0;
            pac_ia_key[0] <= 32'b0;
            pac_ia_key[1] <= 32'b0;
            pac_ia_key[2] <= 32'b0;
            pac_ia_key[3] <= 32'b0;
            pac_da_key[0] <= 32'b0;
            pac_da_key[1] <= 32'b0;
            pac_da_key[2] <= 32'b0;
            pac_da_key[3] <= 32'b0;
            ktrr_base   <= 32'b0;
            ktrr_limit  <= 32'b0;
            ktrr_locked <= 1'b0;
            aprr           <= 32'h0000_0FFF; // all-pass, unlocked
            sprr           <= SPRR_RESET;
            G                 <= 1'b0;
            gxf_vec           <= 32'b0;
            gxf_ret           <= 32'b0;
            gxf_protect       <= 1'b0;
            gxf_trap_in_guard <= 1'b0;
            GT                <= 1'b0;
            gxf_tvec          <= 32'b0;
            gxf_epc           <= 32'b0;
            gxf_cause         <= 32'b0;
            gxf_tval          <= 32'b0;
            mte_ctrl       <= 32'b0;
            mte_seed       <= 32'd1;
            mte_status     <= 2'b00;
            mte_fault_addr <= 32'b0;
            priv_mode <= 2'b11;
        end else if (!stall) begin
            // B1: no architectural trap/CSR state may move while the pipeline is stalled
            // (PAC/AUT); the frozen instruction has not retired. Gating the whole block on
            // ~stall makes a fault coincident with a PAC stall wait for the stall to clear.
            if (exc_valid) begin
                if (G && !GT) begin
                    // Guarded exception: self-handle at gxf_tvec, stay guarded, leave the
                    // kernel's trap state untouched -- the untrusted kernel is never in the loop (A1).
                    gxf_epc           <= pc_current;
                    gxf_cause         <= {27'b0, trap_cause};
                    gxf_tval          <= trap_val;
                    GT                <= 1'b1;
                    gxf_trap_in_guard <= 1'b1;
                end else if (G && GT) begin
                    // Nested guarded fault (the guarded handler itself faulted): terminal.
                    // Drop to the kernel with a distinct cause and NO guarded resume path.
                    mepc   <= pc_current;
                    mcause <= {27'b0, CAUSE_GXF_DOUBLE};
                    mtval  <= trap_val;
                    mstatus[12:11] <= priv_mode;
                    mstatus[7]     <= mstatus[3];
                    mstatus[3]     <= 1'b0;
                    priv_mode      <= 2'b11;
                    G              <= 1'b0;
                    GT             <= 1'b0;
                    gxf_trap_in_guard <= 1'b1;
                end else begin
                    // Normal exception (G=0): standard M-mode trap entry.
                    mepc   <= pc_current;
                    mcause <= {27'b0, trap_cause};
                    mtval  <= trap_val;
                    mstatus[12:11] <= priv_mode;  // MPP
                    mstatus[7]     <= mstatus[3]; // MPIE = MIE
                    mstatus[3]     <= 1'b0;       // MIE = 0
                    priv_mode      <= 2'b11;      // enter M-mode
                end
            end else if (is_mret) begin
                // MRET never raises G (the MPG resume path is gone): G rises only via genter,
                // so plain M-mode can't choose a PC at which G becomes 1 (A1).
                priv_mode      <= mstatus[12:11]; // restore from MPP
                G              <= 1'b0;
                mstatus[3]     <= mstatus[7];     // MIE = MPIE
                mstatus[7]     <= 1'b1;
                mstatus[12:11] <= 2'b00;          // MPP = U
            end else if (is_genter) begin
                // M-mode-only (controller). A nested (G=1) genter is caught as gxf_illegal
                // upstream and routes here as a guarded exception, not this branch. Saves
                // PC+4 (call-gate return), not PC.
                gxf_ret <= {pc_plus4[31:2], priv_mode};
                G       <= 1'b1;
            end else if (is_gexit && G) begin
                // Return to the genter call site (or, from a guarded handler, abort the
                // guarded session); clears GT too. gexit with G=0 is illegal upstream.
                priv_mode <= gxf_ret[1:0];
                G         <= 1'b0;
                GT        <= 1'b0;
            end else if (is_gret && GT) begin
                // Phase 6: resume the faulted guarded code at gxf_epc (redirect in the
                // trap_pc mux); G stays 1, the guarded-trap context ends. gret with GT=0
                // is illegal upstream.
                GT <= 1'b0;
            end else if (tag_async_set) begin
                // Sticky: only the first fault is latched until software clears it.
                // Mutually exclusive with csr_write below (a load/store can't also be a CSR op).
                if (!mte_status[0]) begin
                    mte_status[0]  <= 1'b1;
                    mte_status[1]  <= tag_is_store;
                    mte_fault_addr <= tag_fault_addr;
                end
            end else if (csr_req) begin
                // csr_req, not csr_write: reaching this branch already implies ~exc_valid,
                // ~is_mret, ~is_genter, ~(is_gexit & G), ~(is_gret & GT) -- i.e. ~trap_taken --
                // so the late trap_taken stays out of every CSR register's write path (perf C1).
                case (csr_addr)
                    // mstatus is WARL to the fields this core defines: MIE[3], MPIE[7], MPP[12:11]
                    // (legal U=00/M=11, else keep old -- F11). All other bits read 0, including
                    // b13 (ex-MPG, retired by the Phase 6 guarded-exception model).
                    12'h300: mstatus <= {19'b0,
                                         (csr_new_val[12:11] == 2'b00 || csr_new_val[12:11] == 2'b11)
                                             ? csr_new_val[12:11] : mstatus[12:11],
                                         3'b0, csr_new_val[7], 3'b0, csr_new_val[3], 3'b0};
                    // mtvec MODE (b1:0) is WARL to 0 (direct): no vectored trap delivery, so
                    // MODE bits must not survive to be used as a trap PC (audit F11).
                    12'h305: mtvec    <= {csr_new_val[31:2], 2'b00};
                    12'h340: mscratch <= csr_new_val;
                    12'h341: mepc     <= csr_new_val;
                    12'h342: mcause   <= csr_new_val;
                    12'h343: mtval    <= csr_new_val;
                    12'h3A0: begin
                        // PMP config: locked bytes are read-only
                        if (!pmpcfg0[7])  pmpcfg0[7:0]   <= csr_new_val[7:0];
                        if (!pmpcfg0[15]) pmpcfg0[15:8]  <= csr_new_val[15:8];
                        if (!pmpcfg0[23]) pmpcfg0[23:16] <= csr_new_val[23:16];
                        if (!pmpcfg0[31]) pmpcfg0[31:24] <= csr_new_val[31:24];
                    end
                    12'h3B0: begin
                        // Also blocked if the next entry uses TOR and is locked
                        if (!pmpcfg0[7] && !(pmpcfg0[15] && pmpcfg0[12:11] == 2'b01))
                            pmpaddr[0] <= csr_new_val;
                    end
                    12'h3B1: begin
                        if (!pmpcfg0[15] && !(pmpcfg0[23] && pmpcfg0[20:19] == 2'b01))
                            pmpaddr[1] <= csr_new_val;
                    end
                    12'h3B2: begin
                        if (!pmpcfg0[23] && !(pmpcfg0[31] && pmpcfg0[28:27] == 2'b01))
                            pmpaddr[2] <= csr_new_val;
                    end
                    12'h3B3: begin
                        if (!pmpcfg0[31])
                            pmpaddr[3] <= csr_new_val;
                    end
                    12'h7C0: pac_ia_key[0] <= csr_new_val;
                    12'h7C1: pac_ia_key[1] <= csr_new_val;
                    12'h7C2: pac_ia_key[2] <= csr_new_val;
                    12'h7C3: pac_ia_key[3] <= csr_new_val;
                    12'h7C4: pac_da_key[0] <= csr_new_val;
                    12'h7C5: pac_da_key[1] <= csr_new_val;
                    12'h7C6: pac_da_key[2] <= csr_new_val;
                    12'h7C7: pac_da_key[3] <= csr_new_val;
                    12'h7C8: if (!ktrr_locked) ktrr_base  <= csr_new_val;
                    12'h7C9: if (!ktrr_locked) ktrr_limit <= csr_new_val;
                    12'h7CA: if (!ktrr_locked) ktrr_locked <= csr_new_val[0];
                    CSR_APRR: begin
                        // Free until locked (b31, sticky). Once locked, mask can only
                        // tighten (AND) -- dropped permissions never come back.
                        if (!aprr[31]) aprr <= csr_new_val;
                        else           aprr <= 32'h8000_0000 | (aprr[11:0] & csr_new_val[11:0]);
                    end
                    CSR_SPRR: if (!sprr[30]) sprr <= csr_new_val; // write-once, like ktrr_lock
                    CSR_MTE_CTRL:       mte_ctrl       <= csr_new_val;
                    CSR_MTE_SEED:       mte_seed       <= csr_new_val;
                    CSR_MTE_STATUS:     mte_status     <= mte_status & csr_new_val[1:0]; // clear-only: HW sets, SW can only clear (csrc)
                    CSR_MTE_FAULT_ADDR: mte_fault_addr <= csr_new_val;
                    // Frozen once gxf_protect is set -- not even guarded code can move the
                    // call gate / guarded trap vector after commit.
                    CSR_GXF_VEC:  if (!gxf_protect) gxf_vec  <= csr_new_val;
                    CSR_GXF_TVEC: if (!gxf_protect) gxf_tvec <= csr_new_val;  // Phase 6, frozen like gxf_vec
                    // gxf_epc is guarded-writable: the guarded handler adjusts it (e.g. +4) to
                    // skip a faulting instruction before gret. Guarded-only gating (G required
                    // once PROTECT) is enforced upstream via is_guarded_csr. gxf_cause/gxf_tval
                    // are hardware-only (no write case -> writes ignored, software read-only).
                    CSR_GXF_EPC:  gxf_epc <= csr_new_val;
                    // gxf_ret is hardware-only now (written by genter, read by gexit): no SW
                    // write path, closing the A1 gxf_ret redirect facet.
                    CSR_GXF_CTRL: begin
                        if (!gxf_protect) gxf_protect <= csr_new_val[1]; // write-once
                        gxf_trap_in_guard <= csr_new_val[2];             // software-clearable
                    end
                    default: ;
                endcase
            end
        end
    end

    // Exception vector: guarded exception -> guarded handler (Phase 6); normal exception or
    // nested-guarded (double) fault -> mtvec.
    assign exc_pc    = (G && !GT) ? gxf_tvec : mtvec;
    assign ret_taken = is_mret || is_genter || (is_gexit & G) || (is_gret & GT);
    always_comb begin
        if (is_mret)
            ret_pc = mepc;
        else if (is_genter)
            ret_pc = gxf_vec;
        else if (is_gexit & G)
            ret_pc = {gxf_ret[31:2], 2'b00};
        else if (is_gret & GT)
            ret_pc = gxf_epc;                      // Phase 6: resume faulted guarded code
        else
            ret_pc = 32'b0;
    end
    // Exceptions take priority over the instruction's own redirect.
    assign trap_taken = exc_valid || ret_taken;
    assign trap_pc    = exc_valid ? exc_pc : ret_pc;

    // SVA (Phase V.2): the one-way-lock invariants that make these CSRs security-load-
    // bearing, checked every cycle so a future refactor can't silently weaken them.
    assert property (@(posedge clk) disable iff (reset)
        $past(ktrr_locked) |-> ktrr_locked);
    assert property (@(posedge clk) disable iff (reset)
        $past(aprr[31]) |-> aprr[31]);                                  // LOCK sticky
    assert property (@(posedge clk) disable iff (reset)
        $past(aprr[31]) |-> ((aprr[11:0] & ~$past(aprr[11:0])) == 12'b0)); // monotonic tighten
    assert property (@(posedge clk) disable iff (reset)
        $past(sprr[30]) |-> (sprr == $past(sprr)));                     // whole register frozen
    assert property (@(posedge clk) disable iff (reset)
        $past(gxf_protect) |-> (gxf_vec == $past(gxf_vec)));            // call gate frozen
    assert property (@(posedge clk) disable iff (reset)
        $past(gxf_protect) |-> gxf_protect);                            // PROTECT sticky

    // Phase 6: G rises ONLY on genter (which always lands at the frozen gxf_vec). The
    // MRET-restores-G path is gone, so plain M-mode can never choose the PC at which G
    // becomes 1 (closes audit A1).
    assert property (@(posedge clk) disable iff (reset)
        $rose(G) |-> $past(is_genter));
    // G falls on gexit, an MRET executed by guarded code, or a nested-guarded (double) fault.
    assert property (@(posedge clk) disable iff (reset)
        $fell(G) |-> ($past(is_gexit) || $past(is_mret) || $past(exc_valid)));

    // B1: a PAC/AUT stall must not move any architectural trap state -- the frozen
    // instruction has not retired, so committing a trap mid-stall corrupts saved state.
    // (Legit AUT-fail traps fire on the qarma_valid cycle, where stall is already 0.)
    assert property (@(posedge clk) disable iff (reset)
        $past(stall) |-> (priv_mode == $past(priv_mode)
                       && mstatus   == $past(mstatus)
                       && mepc      == $past(mepc)
                       && mcause    == $past(mcause)
                       && G         == $past(G)
                       && GT        == $past(GT)
                       && gxf_epc   == $past(gxf_epc)
                       && gxf_cause == $past(gxf_cause)
                       && gxf_tval  == $past(gxf_tval)));

    // SVA (Phase 6): guarded exceptions self-handle and never disturb kernel trap state.
    assert property (@(posedge clk) disable iff (reset)
        (exc_valid & G & ~GT & ~stall) |=> (G && GT && (pc_current == $past(gxf_tvec))
            && $stable(mepc) && $stable(mcause) && $stable(mstatus)));
    // gret resumes the faulted guarded code at gxf_epc, still guarded, ending the GT context.
    assert property (@(posedge clk) disable iff (reset)
        (is_gret & GT & ~stall) |=> (G && !GT && (pc_current == $past(gxf_epc))));
    // A nested guarded fault is terminal: drops out of guard with the double-fault cause.
    assert property (@(posedge clk) disable iff (reset)
        (exc_valid & G & GT & ~stall) |=> (!G && !GT && (mcause == {27'b0, CAUSE_GXF_DOUBLE})));
    // The guarded trap vector is frozen once PROTECT is set (like gxf_vec).
    assert property (@(posedge clk) disable iff (reset)
        $past(gxf_protect) |-> (gxf_tvec == $past(gxf_tvec)));
endmodule
