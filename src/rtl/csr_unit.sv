module csr_unit
    import mie_pkg::*;
#(
    // v2 config: a feature built without keeps its registers at their reset values (so
    // synthesis drops them) and reads 0; its CSR addresses trap upstream (is_known_csr).
    parameter bit ENABLE_M    = 1'b1,
    parameter int PMP_ENTRIES = 4,
    // Physical PMP entries (4, 8 or 16; mie_pkg::pmp_np). riscv_cpu passes it.
    parameter int NPP = (PMP_ENTRIES <= 4) ? 4 : ((PMP_ENTRIES <= 8) ? 8 : 16),
    parameter bit ENABLE_PAC  = 1'b1,
    parameter bit ENABLE_KTRR = 1'b1,
    parameter bit ENABLE_MTE  = 1'b1,
    parameter bit ENABLE_EMTE = 1'b1,
    parameter bit ENABLE_APRR = 1'b1,
    parameter bit ENABLE_SPRR = 1'b1,
    parameter bit ENABLE_GXF  = 1'b1,
    parameter bit ENABLE_ZICNTR = 1'b1,
    parameter bit ENABLE_IRQ    = 1'b1,
    parameter bit ENABLE_A      = 1'b1,
    parameter bit ENABLE_C      = 1'b1,
    parameter bit ENABLE_B      = 1'b1,   // Zba, Zbb and Zbs all built in (misa.B)
    parameter bit ENABLE_ZKR    = 1'b1,   // seed CSR, mseccfg.USEED
    parameter bit ENABLE_SDTRIG = 1'b1,   // two mcontrol6 triggers, tcontrol
    parameter bit ENABLE_ZFINX  = 1'b1    // fflags, frm, fcsr
) (
    input  logic        clk,
    input  logic        reset,
    input  logic        stall,      // pipeline frozen (PAC/AUT or RV32M); trap state must not move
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

    input  logic        csr_req,    // a CSR write (is_csr, writes, ~stall); trap gating is done here
    input  logic [11:0] csr_addr,
    input  logic [31:0] csr_wdata,
    input  logic [2:0]  csr_op,     // funct3
    output logic [31:0] csr_rdata,

    output logic [1:0]  priv_mode,  // 11=M, 00=U
    output logic [1:0]  data_priv,  // privilege for load/store checks (mstatus.MPRV)
    output logic [2:0]  mcounteren_out, // Zicntr: U-mode may read cycle (b0), time (b1), instret (b2)
    // Zkr: the SoC's entropy source, read through seed; es_take = this instruction consumed it
    input  logic [1:0]  es_opst,
    input  logic [15:0] es_entropy,
    output logic        es_take,
    output logic        mseccfg_useed_out,  // U-mode may access seed (checked in riscv_cpu)
    // Sdtrig: each trigger's enables and compare value (matched in riscv_cpu), tcontrol.mte.
    output logic [1:0]  tr_exec, tr_load, tr_store, tr_m, tr_u, tr_napot,
    output logic [63:0] tr_tdata2,
    output logic        tr_mte,
    // Zfinx: the rounding mode in force; fp_done = an FP instruction completes this cycle (its
    // flags accrue unless an interrupt takes the cycle).
    output logic [2:0]  frm_out,
    input  logic        fp_done,
    input  logic [4:0]  fp_flags,

    // Machine interrupts (ENABLE_IRQ): the pins, the platform timer, and the decision.
    input  logic        irq_msip, irq_mtip, irq_meip,
    input  logic [63:0] mtime,
    input  logic        is_wfi,
    output logic        irq_take,   // take an interrupt instead of this instruction (into exc_valid)
    output logic [4:0]  irq_cause,  // its code (11/3/7); riscv_cpu feeds it back as trap_cause
    output logic        wfi_wake,   // some interrupt is pending and enabled in mie (WFI completes)

    output logic [8*NPP-1:0]  pmpcfg_out,    // one byte per entry
    output logic [32*NPP-1:0] pmpaddr_out,   // pmpaddr0..NPP-1

    output logic [127:0] pac_ia_key_out,
    output logic [127:0] pac_da_key_out,

    output logic [31:0] ktrr_base_out,
    output logic [31:0] ktrr_limit_out,
    output logic        ktrr_locked_out,

    // APRR (Phase 3)
    output logic [3*NPP-1:0]  aprr_mask_out, // {X,W,R} per entry, all-pass = 1s

    // SPRR (Phase 4)
    output logic [31:0] sprr_out,

    // GXF (Phase 5 / Phase 6)
    output logic        gxf_g_out,
    output logic        gxf_gt_out,      // guarded-trap-active (Phase 6)
    output logic        gxf_protect_out,

    // MTE (Phase 1)
    output logic [31:0] mte_ctrl_out,
    output logic [31:0] mte_seed_new,    // the value being written (the register lags a cycle)
    output logic         mte_seed_we,     // pulses when software writes mte_seed
    input  logic         tag_async_set,   // from mte_unit: latch a new async fault
    input  logic         tag_is_store,
    input  logic [31:0]  tag_fault_addr
);

    logic [31:0] mstatus;   // MIE[3], MPIE[7], MPP[12:11]
    logic [31:0] mtvec;     // BASE, bits 1:0 always 0
    logic        mtvec_vec; // MODE = 01, vectored (ENABLE_IRQ)
    logic        vec_on;
    assign vec_on = ENABLE_IRQ & mtvec_vec;   // constant 0 without IRQ
    logic [31:0] mscratch;
    logic [31:0] mepc;
    logic [31:0] mcause;
    logic [31:0] mtval;

    // PMP: up to 16 entries. pmpcfg0 holds entries 0-3, pmpcfg1..3 entries 4-15. Entries
    // past PMP_ENTRIES are never written and reach nothing (their reads and outputs are tied
    // off below), so synthesis drops them.
    if (NPP != pmp_np(PMP_ENTRIES)) begin : g_cfg_npp
        $fatal(1, "csr_unit: NPP must be pmp_np(PMP_ENTRIES)");
    end
    logic [31:0] pmpcfg0, pmpcfg1, pmpcfg2, pmpcfg3;
    logic [31:0] pmpaddr [16];

    // PAC keys: 128 bits each, split across 4 CSRs
    // k0 = {[1],[0]} (core key), w0 = {[3],[2]} (whitening key)
    logic [31:0] pac_ia_key [4]; // 0x7C0–0x7C3
    logic [31:0] pac_da_key [4]; // 0x7C4–0x7C7

    // KTRR (Kernel Text Read-Only Region)
    logic [31:0] ktrr_base;     // 0x7C8
    logic [31:0] ktrr_limit;    // 0x7C9
    logic        ktrr_locked;   // 0x7CA bit 0

    // APRR (Phase 3): b[11:0] = 4 entries x {X,W,R} at [3i+2:3i], b31 LOCK. aprr1..3
    // (0x7D8-0x7DA) hold entries 4-7, 8-11, 12-15 the same way, under aprr's LOCK.
    logic [31:0] aprr;          // 0x7CF
    logic [11:0] aprr_hi [3];   // 0x7D8-0x7DA
    logic [47:0] aprr_all;
    assign aprr_all = {aprr_hi[2], aprr_hi[1], aprr_hi[0], aprr[11:0]};
    // Without APRR (or past the built entries): all-pass.
    for (genvar k = 0; k < NPP; k++) begin : g_aprr_mask
        assign aprr_mask_out[3*k +: 3] = (ENABLE_APRR && k < PMP_ENTRIES) ? aprr_all[3*k +: 3] : 3'b111;
    end

    // SPRR (Phase 4): b[23:0] = 8-entry {X,W,R} LUT at [3c+2:3c], b30 LOCK, b31 EN
    logic [31:0] sprr;          // 0x7D0
    localparam [31:0] SPRR_RESET = {8'b0, 24'b111_110_101_100_011_010_001_000}; // identity LUT, LOCK=0, EN=0
    assign sprr_out = ENABLE_SPRR ? sprr : SPRR_RESET;       // without SPRR: off

    // GXF (Phase 5): G is internal state (not a bare CSR -- mirrored read-only as
    // gxf_ctrl bit 0). mstatus[13] (was MPG) is retired by Phase 6 -- guarded
    // exceptions self-handle, so MRET no longer restores G; the bit reads 0 (WPRI).
    logic        G;
    logic [31:0] gxf_vec;    // 0x7D1: guarded entry vector, frozen once gxf_protect is set
    logic [31:0] gxf_ret;    // 0x7D2: {PC[31:2], priv} ({PC[31:1], priv[0]} with C) saved by genter, restored by gexit (HW-only)
    logic        gxf_protect;      // gxf_ctrl bit1, write-once
    logic        gxf_trap_in_guard; // gxf_ctrl bit2, sticky (set on any trap taken while G=1)
    // GXF guarded exceptions (Phase 6): a trap while G=1 vectors to gxf_tvec, staying
    // guarded, with its own EPC/cause/tval; GT bars nesting and gates gret.
    logic        GT;         // guarded-trap-active (gxf_ctrl bit3, read-only)
    logic [31:0] gxf_tvec;   // 0x7D4: guarded trap vector, frozen once gxf_protect is set
    logic [31:0] gxf_epc;    // 0x7D5: guarded exception PC (HW-written, guarded-writable for skip)
    logic [31:0] gxf_cause;  // 0x7D6: guarded exception cause (HW-written, SW read-only)
    logic [31:0] gxf_tval;   // 0x7D7: guarded exception value (HW-written, SW read-only)
    // Everything below reads G/GT/PROTECT through these, so without GXF they are constant 0
    // and the guarded-trap logic folds away.
    logic G_on, GT_on, protect_on;
    assign G_on       = ENABLE_GXF & G;
    assign GT_on      = ENABLE_GXF & GT;
    assign protect_on = ENABLE_GXF & gxf_protect;
    assign gxf_g_out       = G_on;
    assign gxf_gt_out      = GT_on;
    assign gxf_protect_out = protect_on;

    // MTE (Memory Tagging, Phase 1)
    logic [31:0] mte_ctrl;      // 0x7CB: b0 EN, b1 SYNC, b2 STRICT, b3 STG_EN
    logic [31:0] mte_seed;      // 0x7CC: LFSR reseed value, reset=1
    logic [1:0]  mte_status;    // 0x7CD: b0 sticky fault, b1 was-store (HW-set, SW clear-only)
    logic [31:0] mte_fault_addr; // 0x7CE: first async-faulting stripped addr

    // Entries past PMP_ENTRIES don't exist: their pmpcfg0 bytes read 0 and are not writable
    // (WARL), their pmpaddr reads 0 (and traps as an unknown CSR), so pmp_unit sees them OFF.
    // With no entries at all U-mode is unrestricted, as for a core without PMP.
    function automatic logic [127:0] pmp_cfg_mask(input int n);
        for (int k = 0; k < 16; k++) pmp_cfg_mask[8*k +: 8] = (k < n) ? 8'hFF : 8'h00;
    endfunction
    localparam logic [127:0] PMP_CFG_MASK = pmp_cfg_mask(PMP_ENTRIES);
    logic [127:0] pmpcfg_m;   // the configuration as it exists: absent entries read 0 (OFF)
    assign pmpcfg_m   = {pmpcfg3, pmpcfg2, pmpcfg1, pmpcfg0} & PMP_CFG_MASK;
    assign pmpcfg_out = pmpcfg_m[8*NPP-1:0];
    logic [31:0] pmpaddr_m [16];
    for (genvar k = 0; k < 16; k++) begin : g_pmpaddr_m
        assign pmpaddr_m[k] = (k < PMP_ENTRIES) ? pmpaddr[k] : 32'b0;
    end
    for (genvar k = 0; k < NPP; k++) begin : g_pmpaddr_out
        assign pmpaddr_out[32*k +: 32] = pmpaddr_m[k];
    end
    assign pac_ia_key_out = ENABLE_PAC ? {pac_ia_key[3], pac_ia_key[2], pac_ia_key[1], pac_ia_key[0]} : 128'b0;
    assign pac_da_key_out = ENABLE_PAC ? {pac_da_key[3], pac_da_key[2], pac_da_key[1], pac_da_key[0]} : 128'b0;
    assign ktrr_base_out  = ktrr_base;
    assign ktrr_limit_out = ktrr_limit;
    assign ktrr_locked_out = ENABLE_KTRR & ktrr_locked;   // never locked: the range check folds away
    // mte_ctrl is WARL to the bits the build has: none without MTE, no SYNC/STRICT without EMTE.
    localparam [31:0] MTE_CTRL_MASK = !ENABLE_MTE ? 32'b0 : (ENABLE_EMTE ? 32'hFFFF_FFFF : ~32'h6);
    assign mte_ctrl_out   = mte_ctrl & MTE_CTRL_MASK;
    assign mte_seed_new   = ENABLE_MTE ? csr_new_val : 32'b0;
    // mte_seed_we pulses with the mte_seed write (see en_mte_seed below for the exc_valid-last form).

    localparam [31:0] MTVEC_RESET = 32'h00000100;

    // Zicntr: 64-bit mcycle (every clock, stalls included) and minstret (every instruction
    // that completes: not stalled, no exception). time reads mcycle: the core has no separate
    // timer yet, and the clock is the constant-rate time base. U-mode reads cycle/time/instret
    // only with the matching mcounteren bit (0 at reset), checked in riscv_cpu. A CSR write
    // lands after the increment, as if the instruction had otherwise completed: it replaces
    // the half it names and the other half keeps counting (carry included).
    // mcountinhibit CY (b0) / IR (b2) stop that counter's increment (WARL, reset 0); a write
    // to the counter still lands.
    // Neither counts while G = 1 (guarded code, its guarded traps, and the gexit): otherwise
    // the kernel could read how many instructions and cycles a guarded call took, and so its
    // secret-dependent control flow. genter itself counts (it runs at G = 0).
    // to a counter half wins over that cycle's increment. Without Zicntr, all constant 0.
    // Machine interrupts. mie (MSIE b3, MTIE b7, MEIE b11) is WARL, reset 0; mip's MSIP/MTIP/
    // MEIP follow the pins and ignore writes. An interrupt is taken when one is pending and
    // enabled in mie, and globally enabled: mstatus.MIE in M-mode, always in U-mode. Never
    // while G = 1: guarded code runs with interrupts off, so the kernel never sees a guarded
    // PC or state; a pending one is taken at the first instruction after gexit. Never during
    // a stall (B1: the stalled instruction finishes, is then preempted, and runs again after
    // mret), and never on WFI itself: it completes and the interrupt is taken on the next
    // instruction, so mepc = WFI + 4 (as the spec requires). Priority MEI > MSI > MTI.
    // Built without IRQ: mie and mip read 0, nothing is ever taken.
    logic [2:0] mie_r;          // {MEIE, MTIE, MSIE}
    logic [2:0] mip_w, pend;    // {MEIP, MTIP, MSIP}
    assign mip_w    = ENABLE_IRQ ? {irq_meip, irq_mtip, irq_msip} : 3'b0;
    assign pend     = mip_w & (ENABLE_IRQ ? mie_r : 3'b0);
    assign wfi_wake = |pend;
    assign irq_take = ENABLE_IRQ & (|pend) & (mstatus[3] | (priv_mode == 2'b00))
                    & ~G_on & ~stall & ~is_wfi;
    assign irq_cause = pend[2] ? 5'd11 : (pend[0] ? 5'd3 : 5'd7);

    logic [63:0] mcycle, minstret;
    logic [2:0]  mcounteren;
    logic        inhibit_cy, inhibit_ir;
    logic [63:0] mcycle_inc, minstret_inc;
    // Next values are built from early signals only (decode, ~stall, the CSR operand); the
    // late exc_valid is the single last select (as for the other CSRs, perf C14): an exception
    // suppresses the counter write and the retire, while mcycle still counts the clock.
    assign mcycle_inc   = mcycle + {63'b0, ~G_on & ~inhibit_cy};
    assign minstret_inc = minstret + {63'b0, ~stall & ~G_on & ~inhibit_ir};   // if it retires
    logic        wr_cy_lo, wr_cy_hi, wr_ir_lo, wr_ir_hi;
    assign wr_cy_lo = ENABLE_ZICNTR & csr_go & (csr_addr == 12'hB00);
    assign wr_cy_hi = ENABLE_ZICNTR & csr_go & (csr_addr == 12'hB80);
    assign wr_ir_lo = ENABLE_ZICNTR & csr_go & (csr_addr == 12'hB02);
    assign wr_ir_hi = ENABLE_ZICNTR & csr_go & (csr_addr == 12'hB82);
    logic [63:0] mcycle_wr, minstret_wr;   // the no-exception next values
    assign mcycle_wr   = wr_cy_lo ? {mcycle_inc[63:32], csr_new_val}
                       : (wr_cy_hi ? {csr_new_val, mcycle_inc[31:0]} : mcycle_inc);
    assign minstret_wr = wr_ir_lo ? {minstret_inc[63:32], csr_new_val}
                       : (wr_ir_hi ? {csr_new_val, minstret_inc[31:0]} : minstret_inc);
    assign mcounteren_out = ENABLE_ZICNTR ? mcounteren : 3'b0;

    // misa (read-only; writes are ignored, which WARL allows): MXL = 1 (RV32), I and U always,
    // M, A, B (all of Zba/Zbb/Zbs) and C when built in, X (non-standard extensions) when any MIE feature is: each adds custom
    // opcodes or custom CSRs (KTRR, APRR, SPRR only CSRs).
    localparam logic [31:0] MISA = (32'd1 << 30) | (32'd1 << 8) | (32'd1 << 20)
                                 | (ENABLE_M ? (32'd1 << 12) : 32'd0)
                                 | (ENABLE_A ? (32'd1 << 0) : 32'd0)
                                 | (ENABLE_B ? (32'd1 << 1) : 32'd0)
                                 | (ENABLE_C ? (32'd1 << 2) : 32'd0)
                                 | ((ENABLE_PAC || ENABLE_KTRR || ENABLE_MTE || ENABLE_APRR
                                     || ENABLE_SPRR || ENABLE_GXF) ? (32'd1 << 23) : 32'd0);

    // Sdtrig state (see the write enables below).
    logic       tsel;
    logic [1:0] t_exec, t_load, t_store, t_m, t_u, t_napot;
    logic [63:0] t_tdata2;        // {trigger 1, trigger 0}
    logic       tc_mte, tc_mpte;
    logic       tsel_out, tr_mpte_out;
    assign tsel_out    = ENABLE_SDTRIG & tsel;
    assign tr_mpte_out = ENABLE_SDTRIG & tc_mpte;
    assign tr_mte      = ENABLE_SDTRIG & tc_mte;
    assign tr_exec   = ENABLE_SDTRIG ? t_exec  : 2'b0;
    assign tr_load   = ENABLE_SDTRIG ? t_load  : 2'b0;
    assign tr_store  = ENABLE_SDTRIG ? t_store : 2'b0;
    assign tr_m      = ENABLE_SDTRIG ? t_m     : 2'b0;
    assign tr_u      = ENABLE_SDTRIG ? t_u     : 2'b0;
    assign tr_napot  = ENABLE_SDTRIG ? t_napot : 2'b0;
    assign tr_tdata2 = ENABLE_SDTRIG ? t_tdata2 : 64'b0;

    // Zfinx state, two banks: [0] for G = 0, [1] for guarded code, cleared by genter. The bank
    // follows G, so the kernel never sees flags guarded code raised, nor does its frm steer
    // guarded results, whichever way the core leaves G (gexit, mret, a nested guarded fault).
    logic [4:0] fflags_b0, fflags_b1, fflags;
    logic [2:0] frm_b0, frm_b1, frm;
    assign fflags  = !ENABLE_ZFINX ? 5'b0 : (G_on ? fflags_b1 : fflags_b0);
    assign frm     = !ENABLE_ZFINX ? 3'b0 : (G_on ? frm_b1 : frm_b0);
    assign frm_out = frm;

    // CSR read
    always_comb begin
        case (csr_addr)
            12'h001: csr_rdata = {27'b0, fflags};
            12'h002: csr_rdata = {29'b0, frm};
            12'h003: csr_rdata = {24'b0, frm, fflags};
            12'h300: csr_rdata = mstatus;
            12'h301: csr_rdata = MISA;
            12'h305: csr_rdata = mtvec | {31'b0, vec_on};
            12'h340: csr_rdata = mscratch;
            12'h341: csr_rdata = mepc;
            12'h342: csr_rdata = mcause;
            12'h343: csr_rdata = mtval;
            12'h3A0: csr_rdata = pmpcfg_m[31:0];
            12'h3A1: csr_rdata = pmpcfg_m[63:32];
            12'h3A2: csr_rdata = pmpcfg_m[95:64];
            12'h3A3: csr_rdata = pmpcfg_m[127:96];
            12'h3B0: csr_rdata = pmpaddr_m[0];
            12'h3B1: csr_rdata = pmpaddr_m[1];
            12'h3B2: csr_rdata = pmpaddr_m[2];
            12'h3B3: csr_rdata = pmpaddr_m[3];
            12'h3B4: csr_rdata = pmpaddr_m[4];
            12'h3B5: csr_rdata = pmpaddr_m[5];
            12'h3B6: csr_rdata = pmpaddr_m[6];
            12'h3B7: csr_rdata = pmpaddr_m[7];
            12'h3B8: csr_rdata = pmpaddr_m[8];
            12'h3B9: csr_rdata = pmpaddr_m[9];
            12'h3BA: csr_rdata = pmpaddr_m[10];
            12'h3BB: csr_rdata = pmpaddr_m[11];
            12'h3BC: csr_rdata = pmpaddr_m[12];
            12'h3BD: csr_rdata = pmpaddr_m[13];
            12'h3BE: csr_rdata = pmpaddr_m[14];
            12'h3BF: csr_rdata = pmpaddr_m[15];
            CSR_APRR1: csr_rdata = (ENABLE_APRR && PMP_ENTRIES > 4)  ? {20'b0, aprr_hi[0]} : 32'b0;
            CSR_APRR2: csr_rdata = (ENABLE_APRR && PMP_ENTRIES > 8)  ? {20'b0, aprr_hi[1]} : 32'b0;
            CSR_APRR3: csr_rdata = (ENABLE_APRR && PMP_ENTRIES > 12) ? {20'b0, aprr_hi[2]} : 32'b0;
            12'h7C0: csr_rdata = ENABLE_PAC ? pac_ia_key[0] : 32'b0;
            12'h7C1: csr_rdata = ENABLE_PAC ? pac_ia_key[1] : 32'b0;
            12'h7C2: csr_rdata = ENABLE_PAC ? pac_ia_key[2] : 32'b0;
            12'h7C3: csr_rdata = ENABLE_PAC ? pac_ia_key[3] : 32'b0;
            12'h7C4: csr_rdata = ENABLE_PAC ? pac_da_key[0] : 32'b0;
            12'h7C5: csr_rdata = ENABLE_PAC ? pac_da_key[1] : 32'b0;
            12'h7C6: csr_rdata = ENABLE_PAC ? pac_da_key[2] : 32'b0;
            12'h7C7: csr_rdata = ENABLE_PAC ? pac_da_key[3] : 32'b0;
            12'h7C8: csr_rdata = ENABLE_KTRR ? ktrr_base : 32'b0;
            12'h7C9: csr_rdata = ENABLE_KTRR ? ktrr_limit : 32'b0;
            12'h7CA: csr_rdata = {31'b0, ktrr_locked_out};
            CSR_APRR:           csr_rdata = ENABLE_APRR ? aprr : 32'b0;
            CSR_SPRR:           csr_rdata = ENABLE_SPRR ? sprr : 32'b0;
            CSR_MTE_CTRL:       csr_rdata = mte_ctrl_out;
            CSR_MTE_SEED:       csr_rdata = ENABLE_MTE ? mte_seed : 32'b0;
            CSR_MTE_STATUS:     csr_rdata = ENABLE_MTE ? {30'b0, mte_status} : 32'b0;
            CSR_MTE_FAULT_ADDR: csr_rdata = ENABLE_MTE ? mte_fault_addr : 32'b0;
            CSR_GXF_VEC:  csr_rdata = ENABLE_GXF ? gxf_vec : 32'b0;
            CSR_GXF_RET:  csr_rdata = ENABLE_GXF ? gxf_ret : 32'b0;
            CSR_GXF_CTRL: csr_rdata = {28'b0, GT_on, gxf_trap_in_guard, protect_on, G_on};
            CSR_GXF_TVEC:  csr_rdata = ENABLE_GXF ? gxf_tvec : 32'b0;
            CSR_GXF_EPC:   csr_rdata = ENABLE_GXF ? gxf_epc : 32'b0;
            CSR_GXF_CAUSE: csr_rdata = ENABLE_GXF ? gxf_cause : 32'b0;
            CSR_GXF_TVAL:  csr_rdata = ENABLE_GXF ? gxf_tval : 32'b0;
            12'h306:            csr_rdata = {29'b0, mcounteren_out};
            // seed: {OPST, 0, entropy}; the 16 bits only in ES16 (10), never stale ones.
            12'h015: csr_rdata = !ENABLE_ZKR ? 32'b0
                               : {es_opst, 14'b0, (es_opst == 2'b10) ? es_entropy : 16'b0};
            12'h747: csr_rdata = {23'b0, mseccfg_useed_out, 8'b0};   // mseccfg: USEED only
            CSR_TSELECT:  csr_rdata = {31'b0, tsel_out};
            CSR_TDATA1:   csr_rdata = !ENABLE_SDTRIG ? 32'b0
                                    : {4'd6, 17'b0, 3'b0, t_napot[tsel], t_m[tsel], 2'b0, t_u[tsel],
                                       t_exec[tsel], t_store[tsel], t_load[tsel]};
            CSR_TDATA2:   csr_rdata = !ENABLE_SDTRIG ? 32'b0 : (tsel ? t_tdata2[63:32] : t_tdata2[31:0]);
            CSR_TINFO:    csr_rdata = ENABLE_SDTRIG ? 32'h0100_0040 : 32'b0;   // version 1, type 6
            CSR_TCONTROL: csr_rdata = {24'b0, tr_mpte_out, 3'b0, tr_mte, 3'b0};
            12'h320:            csr_rdata = ENABLE_ZICNTR ? {29'b0, inhibit_ir, 1'b0, inhibit_cy} : 32'b0;
            12'hB00, 12'hC00: csr_rdata = ENABLE_ZICNTR ? mcycle[31:0]  : 32'b0;
            12'hB80, 12'hC80: csr_rdata = ENABLE_ZICNTR ? mcycle[63:32] : 32'b0;
            // time: the platform timer with interrupts (CLINT mtime), else the cycle count.
            12'hC01: csr_rdata = !ENABLE_ZICNTR ? 32'b0 : (ENABLE_IRQ ? mtime[31:0]  : mcycle[31:0]);
            12'hC81: csr_rdata = !ENABLE_ZICNTR ? 32'b0 : (ENABLE_IRQ ? mtime[63:32] : mcycle[63:32]);
            12'h304: csr_rdata = ENABLE_IRQ ? {20'b0, mie_r[2], 3'b0, mie_r[1], 3'b0, mie_r[0], 3'b0} : 32'b0;
            12'h344: csr_rdata = {20'b0, mip_w[2], 3'b0, mip_w[1], 3'b0, mip_w[0], 3'b0};
            12'hB02, 12'hC02:          csr_rdata = ENABLE_ZICNTR ? minstret[31:0]  : 32'b0;
            12'hB82, 12'hC82:          csr_rdata = ENABLE_ZICNTR ? minstret[63:32] : 32'b0;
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

    // ---------------------------------------------------------------------------------------
    // CSR-file state update (perf C14). Each register has an explicit write enable and next
    // value, built from early signals (decode, CSR state, the CSR operand). The late exc_valid
    // comes in as the final AND/select, so the fault merge reaches each flop's enable within a
    // gate or two. Before C14, yosys extracted these enables from one long if/else chain and
    // the fault OR ended up ~6 levels deep. The priority is exactly that chain's, all of it
    // gated on ~stall:
    //   1. exception: guarded (G & ~GT) / nested guarded (G & GT) / normal (G = 0)
    //   2. mret   3. genter   4. gexit (G)   5. gret (GT)
    //   6. async MTE fault latch   7. software CSR write (csr_req)
    // B1: no architectural trap/CSR state may move while the pipeline is stalled (PAC/AUT or
    // RV32M): the frozen instruction has not retired, so a fault coincident with a stall
    // waits for the stall to clear. (mcycle is the one exception: it counts clocks.)
    // A software write (step 7) never commits alongside a trap or a redirect, yet the late
    // trap_taken stays out of every CSR register's write path (perf C1): ~ret_taken is
    // early, and exc_valid is applied last.
    // ---------------------------------------------------------------------------------------
    logic g_trap, g_double;
    assign g_trap   = G_on & ~GT_on;   // guarded exception: self-handle at gxf_tvec
    assign g_double = G_on & GT_on;    // nested guarded fault: terminal, to the kernel

    // Steps 2..7 of the chain above, one-hot (exception excluded later, by exc_valid).
    logic s_mret, s_genter, s_gexit, s_gret, s_tag, s_csr;
    assign s_mret   = is_mret;
    assign s_genter = ~is_mret & is_genter;
    assign s_gexit  = ~is_mret & ~is_genter & is_gexit & G_on;
    assign s_gret   = ~is_mret & ~is_genter & ~(is_gexit & G_on) & is_gret & GT_on;
    assign s_tag    = ~ret_taken & tag_async_set;   // ret_taken = OR of steps 2..5
    assign s_csr    = ~ret_taken & ~tag_async_set & csr_req;

    logic go, csr_go;              // this cycle commits (not stalled); a software write would
    assign go     = ~stall;
    assign csr_go = go & s_csr;

    // Software write enables: (early part) & ~exc_valid. Lock checks are part of the early term.
    logic en_mtvec, en_mscratch, en_ktrr_base, en_ktrr_limit, en_ktrr_locked;
    logic en_aprr, en_sprr, en_mte_ctrl, en_mte_seed, en_gxf_vec, en_gxf_tvec, en_gxf_protect;
    logic [3:0]  en_iakey, en_dakey;
    logic [15:0] en_pmpcfg, en_pmpaddr, pmpaddr_locked;
    logic [2:0]  en_aprr_hi;
    // pmpaddr[i] is read-only when entry i is locked, or when entry i+1 is a locked TOR
    // entry (its base is pmpaddr[i]). From the masked config: an absent entry is never locked.
    for (genvar i = 0; i < 16; i++) begin : g_pmp_lock
        if (i < 15) begin : g_next
            assign pmpaddr_locked[i] = pmpcfg_m[8*i+7]
                                     | (pmpcfg_m[8*(i+1)+7] & (pmpcfg_m[8*(i+1)+3 +: 2] == 2'b01));
        end else begin : g_last
            assign pmpaddr_locked[i] = pmpcfg_m[8*i+7];
        end
        // PMP config: locked bytes are read-only (byte i%4 of pmpcfg(i/4)).
        assign en_pmpcfg[i]  = (i < PMP_ENTRIES)
                             & (csr_go & (csr_addr == 12'(12'h3A0 + i / 4)) & ~pmpcfg_m[8*i+7]) & ~exc_valid;
        assign en_pmpaddr[i] = (i < PMP_ENTRIES) & (csr_go & (csr_addr == 12'(12'h3B0 + i)) & ~pmpaddr_locked[i]) & ~exc_valid;
    end
    for (genvar k = 0; k < 3; k++) begin : g_aprr_hi_en
        assign en_aprr_hi[k] = (ENABLE_APRR && PMP_ENTRIES > 4 * (k + 1))
                             & (csr_go & (csr_addr == 12'(CSR_APRR1 + k))) & ~exc_valid;
    end

    assign en_mtvec       = (csr_go & (csr_addr == 12'h305)) & ~exc_valid;
    assign en_mscratch    = (csr_go & (csr_addr == 12'h340)) & ~exc_valid;
    for (genvar i = 0; i < 4; i++) begin : g_csr_en
        assign en_iakey[i]   = (csr_go & (csr_addr == 12'(12'h7C0 + i))) & ~exc_valid;
        assign en_dakey[i]   = (csr_go & (csr_addr == 12'(12'h7C4 + i))) & ~exc_valid;
    end
    assign en_ktrr_base   = (csr_go & (csr_addr == 12'h7C8) & ~ktrr_locked) & ~exc_valid;
    assign en_ktrr_limit  = (csr_go & (csr_addr == 12'h7C9) & ~ktrr_locked) & ~exc_valid;
    assign en_ktrr_locked = (csr_go & (csr_addr == 12'h7CA) & ~ktrr_locked) & ~exc_valid;
    assign en_aprr        = (csr_go & (csr_addr == CSR_APRR)) & ~exc_valid;
    assign en_sprr        = (csr_go & (csr_addr == CSR_SPRR) & ~sprr[30]) & ~exc_valid; // write-once, like ktrr_lock
    assign en_mte_ctrl    = (csr_go & (csr_addr == CSR_MTE_CTRL)) & ~exc_valid;
    assign en_mte_seed    = (csr_go & (csr_addr == CSR_MTE_SEED)) & ~exc_valid;
    // The LFSR reseed pulse: csr_req & ~trap_taken & addr as before, with ~ret_taken early and
    // exc_valid last. csr_req already carries ~stall; unlike en_mte_seed it has no
    // ~tag_async_set term, which keeps it bit-exact with the old pulse.
    assign mte_seed_we    = (csr_req & ~ret_taken & (csr_addr == CSR_MTE_SEED)) & ~exc_valid;
    // Frozen once gxf_protect is set: not even guarded code can move the call gate or the
    // guarded trap vector after commit.
    assign en_gxf_vec     = (csr_go & (csr_addr == CSR_GXF_VEC)  & ~protect_on) & ~exc_valid;
    assign en_gxf_tvec    = (csr_go & (csr_addr == CSR_GXF_TVEC) & ~protect_on) & ~exc_valid;
    assign en_gxf_protect = (csr_go & (csr_addr == CSR_GXF_CTRL) & ~protect_on) & ~exc_valid; // write-once

    logic en_mie;
    assign en_mie = ENABLE_IRQ & (csr_go & (csr_addr == 12'h304)) & ~exc_valid;
    logic en_mcountinhibit;
    assign en_mcountinhibit = ENABLE_ZICNTR & (csr_go & (csr_addr == 12'h320)) & ~exc_valid;
    logic en_mcounteren;
    assign en_mcounteren  = ENABLE_ZICNTR & (csr_go & (csr_addr == 12'h306)) & ~exc_valid;
    // Zkr: a seed access retires (write enables' gating) and the source had 16 bits: consumed.
    // A trapped, interrupted or stalled access takes nothing.
    logic en_mseccfg, useed;
    assign es_take    = ENABLE_ZKR & (csr_go & (csr_addr == 12'h015) & (es_opst == 2'b10)) & ~exc_valid;
    assign en_mseccfg = ENABLE_ZKR & (csr_go & (csr_addr == 12'h747)) & ~exc_valid;
    assign mseccfg_useed_out = ENABLE_ZKR & useed;

    // Sdtrig: two mcontrol6 triggers (tselect picks the one tdata1/tdata2 show). tdata1 keeps
    // only match (equal 0 / NAPOT 1, WARL: anything else stores 0), m, u, execute, store,
    // load; the rest of mcontrol6 reads 0. tdata2 is the compare address: with match = NAPOT,
    // all ones in bits 30:0 store bit 30 as 0 (maskmax6 = 31: bit 31 is always compared).
    // tcontrol: a trap the kernel sees sets mpte = mte, mte = 0; mret sets mte = mpte; a
    // guarded exception and gret leave it alone (the kernel must not learn of a guarded
    // trap). Built without: all constant 0.
    // tdata1/tdata2 enables per trigger: tselect is decoded ahead of the late exc_valid.
    logic en_tsel, en_tctl;
    logic [1:0] en_tdata1, en_tdata2, tsel_1h;
    assign tsel_1h   = {tsel, ~tsel};
    logic [31:0] nx_tdata2;
    assign en_tsel   = ENABLE_SDTRIG & (csr_go & (csr_addr == CSR_TSELECT)) & ~exc_valid;
    assign en_tdata1 = {2{ENABLE_SDTRIG & csr_go & (csr_addr == CSR_TDATA1)}} & tsel_1h & {2{~exc_valid}};
    assign en_tdata2 = {2{ENABLE_SDTRIG & csr_go & (csr_addr == CSR_TDATA2)}} & tsel_1h & {2{~exc_valid}};
    assign nx_tdata2 = (t_napot[tsel] && csr_new_val[30:0] == 31'h7FFF_FFFF)
                     ? {csr_new_val[31], 1'b0, csr_new_val[29:0]} : csr_new_val;
    assign en_tctl   = ENABLE_SDTRIG & (exc_valid ? (go & ~g_trap)
                                                  : (go & (s_mret | (s_csr & (csr_addr == CSR_TCONTROL)))));

    // Zfinx: software writes (fflags, frm, fcsr) and the flags of a completing FP instruction go
    // to the bank in force; genter clears the guarded one. fp_done already carries ~stall.
    logic       wr_fflags, wr_frm;
    logic       en_fflags, en_frm, en_fgen;
    logic [4:0] nx_fflags;
    logic [2:0] nx_frm;
    assign wr_fflags = csr_go & ((csr_addr == 12'h001) | (csr_addr == 12'h003));
    assign wr_frm    = csr_go & ((csr_addr == 12'h002) | (csr_addr == 12'h003));
    assign en_fflags = (ENABLE_ZFINX & (wr_fflags | fp_done)) & ~exc_valid;
    assign en_frm    = (ENABLE_ZFINX & wr_frm) & ~exc_valid;
    assign en_fgen   = (ENABLE_ZFINX & go & s_genter) & ~exc_valid;
    assign nx_fflags = fp_done ? (fflags | fp_flags) : csr_new_val[4:0];
    assign nx_frm    = csr_addr[0] ? csr_new_val[7:5] : csr_new_val[2:0];

    // APRR: free until locked (b31, sticky). Once locked the mask can only tighten (AND):
    // dropped permissions never come back.
    logic [31:0] nx_aprr;
    assign nx_aprr = aprr[31] ? (32'h8000_0000 | {20'b0, aprr[11:0] & csr_new_val[11:0]}) : csr_new_val;

    // mstatus is WARL to the fields this core defines: MIE[3], MPIE[7], MPP[12:11] (legal
    // U=00/M=11, else keep old: F11), MPRV[17]. All other bits read 0, including b13 (ex-MPG,
    // retired by the Phase 6 guarded-exception model). Trap entry: MPP = priv, MPIE = MIE,
    // MIE = 0. MRET: MIE = MPIE, MPIE = 1, MPP = U, and MPRV = 0 unless it returns to M.
    // MPRV: M-mode loads and stores are checked as MPP (fetches never are). Ignored while
    // G = 1, so the kernel can't change what memory guarded code may touch.
    assign data_priv = (mstatus[17] & (priv_mode == 2'b11) & ~G_on) ? mstatus[12:11] : priv_mode;
    logic        en_mstatus;
    logic [31:0] nx_mstatus, trap_mstatus, mret_mstatus, sw_mstatus;
    assign trap_mstatus = {mstatus[31:13], priv_mode, mstatus[10:8], mstatus[3],
                           mstatus[6:4], 1'b0, mstatus[2:0]};
    assign mret_mstatus = {mstatus[31:18], mstatus[17] & (mstatus[12:11] == 2'b11), mstatus[16:13],
                           2'b00, mstatus[10:8], 1'b1, mstatus[6:4], mstatus[7], mstatus[2:0]};
    assign sw_mstatus   = {14'b0, csr_new_val[17], 4'b0,
                           (csr_new_val[12:11] == 2'b00 || csr_new_val[12:11] == 2'b11)
                               ? csr_new_val[12:11] : mstatus[12:11],
                           3'b0, csr_new_val[7], 3'b0, csr_new_val[3], 3'b0};
    assign en_mstatus = exc_valid ? (go & ~g_trap)
                                  : (go & (s_mret | (s_csr & (csr_addr == 12'h300))));
    assign nx_mstatus = exc_valid ? trap_mstatus : (s_mret ? mret_mstatus : sw_mstatus);

    // Kernel trap state: written by a normal or nested-guarded exception, never by a guarded
    // one (the untrusted kernel is never in that loop, A1). A nested guarded fault drops to
    // the kernel with a distinct cause and no guarded resume path.
    logic        en_mepc, en_mcause, en_mtval;
    logic [31:0] nx_mepc, nx_mcause, nx_mtval;
    assign en_mepc   = exc_valid ? (go & ~g_trap) : (csr_go & (csr_addr == 12'h341));
    assign en_mcause = exc_valid ? (go & ~g_trap) : (csr_go & (csr_addr == 12'h342));
    assign en_mtval  = exc_valid ? (go & ~g_trap) : (csr_go & (csr_addr == 12'h343));
    assign nx_mepc   = exc_valid ? pc_current : csr_new_val;
    // An interrupt (never under G, so never g_double) records {1, code} and mtval 0; its
    // code arrives as trap_cause (riscv_cpu selects it early), the top bit is irq_take.
    assign nx_mcause = exc_valid ? {irq_take, 26'b0, g_double ? CAUSE_GXF_DOUBLE : trap_cause}
                                 : csr_new_val;
    assign nx_mtval  = exc_valid ? (irq_take ? 32'b0 : trap_val) : csr_new_val;

    // gxf_ret (saved by genter, see en_gxf_ret below).
    // Format: {PC[31:2], priv}. With C the return address may be 2-aligned, so it becomes
    // {PC[31:1], priv[0]}: priv is M (11) or U (00), one bit tells them apart.
    logic [31:0] gxf_ret_save, gxf_ret_pc;
    logic [1:0]  gxf_ret_priv;
    if (ENABLE_C) begin : g_gxf_ret_c
        assign gxf_ret_save = {pc_plus4[31:1], priv_mode[0]};
        assign gxf_ret_pc   = {gxf_ret[31:1], 1'b0};
        assign gxf_ret_priv = {2{gxf_ret[0]}};
    end else begin : g_gxf_ret
        assign gxf_ret_save = {pc_plus4[31:2], priv_mode};
        assign gxf_ret_pc   = {gxf_ret[31:2], 2'b00};
        assign gxf_ret_priv = gxf_ret[1:0];
    end

    // Privilege: M on a kernel trap, MPP on mret, the saved mode on gexit.
    logic       en_priv;
    logic [1:0] nx_priv;
    assign en_priv = exc_valid ? (go & ~g_trap) : (go & (s_mret | s_gexit));
    assign nx_priv = exc_valid ? 2'b11 : (s_mret ? mstatus[12:11] : gxf_ret_priv);

    // G rises only on genter (which lands at the frozen gxf_vec); MRET never raises it (A1).
    // It falls on mret, gexit and a nested guarded fault.
    logic en_G, nx_G;
    assign en_G = exc_valid ? (go & g_double) : (go & (s_mret | s_genter | s_gexit));
    assign nx_G = ~exc_valid & s_genter;

    // GT: set by a guarded exception, cleared by a nested one, by gexit and by gret (which
    // resumes the faulted guarded code at gxf_epc; G stays 1).
    logic en_GT, nx_GT;
    assign en_GT = exc_valid ? (go & G_on) : (go & (s_gexit | s_gret));
    assign nx_GT = exc_valid & ~GT_on;

    // gxf_trap_in_guard: sticky on any trap taken while G=1, software-clearable.
    logic en_gtig, nx_gtig;
    assign en_gtig = exc_valid ? (go & G_on) : (csr_go & (csr_addr == CSR_GXF_CTRL));
    assign nx_gtig = exc_valid | csr_new_val[2];

    // Guarded exception record. gxf_epc is guarded-writable: the guarded handler adjusts it
    // (e.g. +4) to skip a faulting instruction before gret; guarded-only gating (G required
    // once PROTECT) is enforced upstream via is_guarded_csr. gxf_cause/gxf_tval are
    // hardware-only (no software write path: software read-only).
    logic        en_gxf_epc, en_gxf_rec;
    logic [31:0] nx_gxf_epc;
    assign en_gxf_epc = exc_valid ? (go & g_trap) : (csr_go & (csr_addr == CSR_GXF_EPC));
    assign nx_gxf_epc = exc_valid ? pc_current : csr_new_val;
    assign en_gxf_rec = exc_valid & (go & g_trap);

    // gxf_ret is hardware-only (written by genter, read by gexit): no software write path,
    // closing the A1 gxf_ret redirect facet. A nested (G=1) genter is caught as gxf_illegal
    // upstream and arrives here as an exception. Saves PC+4 (call-gate return), not PC.
    logic en_gxf_ret;
    assign en_gxf_ret = (go & s_genter) & ~exc_valid;
    // A PC-holding CSR (mepc, gxf_epc, gxf_vec, gxf_tvec): with C, bit 0 is always 0 (WARL),
    // so no return or vector can make the pc odd. Without C they keep what is written, as
    // before (the fetch ignores pc[1:0] then).
    function automatic logic [31:0] pc_warl(input logic [31:0] v);
        pc_warl = ENABLE_C ? {v[31:1], 1'b0} : v;
    endfunction

    // MTE async fault: sticky, only the first fault is latched until software clears it.
    // mte_status is clear-only for software: hardware sets it, csrc clears it.
    logic       en_mte_status, en_mte_fault_addr, tag_latch;
    logic [1:0] nx_mte_status;
    assign tag_latch         = s_tag & ~mte_status[0];
    assign en_mte_status     = (go & (tag_latch | (s_csr & (csr_addr == CSR_MTE_STATUS)))) & ~exc_valid;
    assign en_mte_fault_addr = (go & (tag_latch | (s_csr & (csr_addr == CSR_MTE_FAULT_ADDR)))) & ~exc_valid;
    assign nx_mte_status     = s_tag ? {tag_is_store, 1'b1} : (mte_status & csr_new_val[1:0]);

    always_ff @(posedge clk) begin
        if (reset) begin
            mstatus   <= 32'b0;
            mtvec     <= MTVEC_RESET;
            mtvec_vec <= 1'b0;
            mscratch  <= 32'b0;
            mepc      <= 32'b0;
            mcause    <= 32'b0;
            mtval     <= 32'b0;
            pmpcfg0   <= 32'b0;
            pmpcfg1   <= 32'b0;
            pmpcfg2   <= 32'b0;
            pmpcfg3   <= 32'b0;
            for (int i = 0; i < 16; i++) pmpaddr[i] <= 32'b0;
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
            for (int k = 0; k < 3; k++) aprr_hi[k] <= 12'hFFF;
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
            mcycle     <= 64'b0;
            minstret   <= 64'b0;
            mcounteren <= 3'b0;
            useed      <= 1'b0;
            tsel       <= 1'b0;
            t_exec     <= 2'b0;
            t_load     <= 2'b0;
            t_store    <= 2'b0;
            t_m        <= 2'b0;
            t_u        <= 2'b0;
            t_napot    <= 2'b0;
            t_tdata2   <= 64'b0;
            tc_mte     <= 1'b0;
            tc_mpte    <= 1'b0;
            fflags_b0  <= 5'b0;
            fflags_b1  <= 5'b0;
            frm_b0     <= 3'b0;
            frm_b1     <= 3'b0;
            inhibit_cy <= 1'b0;
            inhibit_ir <= 1'b0;
            mie_r      <= 3'b0;
        end else begin
            if (en_mie) mie_r <= {csr_new_val[11], csr_new_val[7], csr_new_val[3]};
            if (en_mseccfg) useed <= csr_new_val[8];
            if (en_fflags & ~G_on) fflags_b0 <= nx_fflags;
            if (en_frm & ~G_on)    frm_b0    <= nx_frm;
            if (en_fgen)                fflags_b1 <= 5'b0;
            else if (en_fflags & G_on)  fflags_b1 <= nx_fflags;
            if (en_fgen)                frm_b1    <= 3'b0;
            else if (en_frm & G_on)     frm_b1    <= nx_frm;
            if (en_tsel) tsel <= csr_new_val[0];
            for (int i = 0; i < 2; i++) begin
                if (en_tdata1[i]) begin
                    t_napot[i] <= csr_new_val[10:7] == 4'd1;
                    t_m[i]     <= csr_new_val[6];
                    t_u[i]     <= csr_new_val[3];
                    t_exec[i]  <= csr_new_val[2];
                    t_store[i] <= csr_new_val[1];
                    t_load[i]  <= csr_new_val[0];
                end
                if (en_tdata2[i]) t_tdata2[32*i +: 32] <= nx_tdata2;
            end
            if (en_tctl) begin
                tc_mte  <= exc_valid ? 1'b0 : (s_mret ? tc_mpte : csr_new_val[3]);
                tc_mpte <= exc_valid ? tc_mte : (s_mret ? tc_mpte : csr_new_val[7]);
            end
            if (ENABLE_ZICNTR) begin
                mcycle <= exc_valid ? mcycle_inc : mcycle_wr;
                if (~exc_valid) minstret <= minstret_wr;
                if (en_mcounteren)     mcounteren <= csr_new_val[2:0];
                if (en_mcountinhibit) begin
                    inhibit_cy <= csr_new_val[0];
                    inhibit_ir <= csr_new_val[2];
                end
            end
            if (en_mstatus)  mstatus  <= nx_mstatus;
            // mtvec MODE (b1:0) is WARL: 00 direct, and 01 vectored with ENABLE_IRQ; anything
            // else is direct. MODE bits never reach a trap PC (audit F11). A vectored BASE is
            // 64-byte aligned (the spec allows per-mode alignment), so a vector is a plain
            // concatenation, no adder.
            if (en_mtvec) begin
                mtvec     <= (ENABLE_IRQ && csr_new_val[1:0] == 2'b01) ? {csr_new_val[31:6], 6'b0}
                                                                       : {csr_new_val[31:2], 2'b00};
                mtvec_vec <= ENABLE_IRQ && csr_new_val[1:0] == 2'b01;
            end
            if (en_mscratch) mscratch <= csr_new_val;
            if (en_mepc)     mepc     <= pc_warl(nx_mepc);
            if (en_mcause)   mcause   <= nx_mcause;
            if (en_mtval)    mtval    <= nx_mtval;
            for (int i = 0; i < 4; i++) begin
                if (en_pmpcfg[i])      pmpcfg0[8*i +: 8] <= csr_new_val[8*i +: 8];
                if (en_pmpcfg[4 + i])  pmpcfg1[8*i +: 8] <= csr_new_val[8*i +: 8];
                if (en_pmpcfg[8 + i])  pmpcfg2[8*i +: 8] <= csr_new_val[8*i +: 8];
                if (en_pmpcfg[12 + i]) pmpcfg3[8*i +: 8] <= csr_new_val[8*i +: 8];
                if (en_iakey[i])   pac_ia_key[i] <= csr_new_val;
                if (en_dakey[i])   pac_da_key[i] <= csr_new_val;
            end
            if (en_ktrr_base)   ktrr_base   <= csr_new_val;
            if (en_ktrr_limit)  ktrr_limit  <= csr_new_val;
            if (en_ktrr_locked) ktrr_locked <= csr_new_val[0];
            if (en_aprr)        aprr        <= nx_aprr;
            for (int i = 0; i < 16; i++)
                if (en_pmpaddr[i]) pmpaddr[i] <= csr_new_val;
            // aprr1..3: free until aprr's LOCK, then they only tighten, like aprr.
            for (int k = 0; k < 3; k++)
                if (en_aprr_hi[k]) aprr_hi[k] <= aprr[31] ? (aprr_hi[k] & csr_new_val[11:0])
                                                          : csr_new_val[11:0];
            if (en_sprr)        sprr        <= csr_new_val;
            if (en_priv)        priv_mode   <= nx_priv;
            if (en_G)           G           <= nx_G;
            if (en_GT)          GT          <= nx_GT;
            if (en_gtig)        gxf_trap_in_guard <= nx_gtig;
            if (en_gxf_protect) gxf_protect <= csr_new_val[1];
            if (en_gxf_vec)     gxf_vec     <= pc_warl(csr_new_val);
            if (en_gxf_tvec)    gxf_tvec    <= pc_warl(csr_new_val);
            if (en_gxf_ret)     gxf_ret     <= gxf_ret_save;
            if (en_gxf_epc)     gxf_epc     <= pc_warl(nx_gxf_epc);
            if (en_gxf_rec) begin
                gxf_cause <= {27'b0, trap_cause};
                gxf_tval  <= trap_val;
            end
            if (en_mte_ctrl)       mte_ctrl       <= csr_new_val;
            if (en_mte_seed)       mte_seed       <= csr_new_val;
            if (en_mte_status)     mte_status     <= nx_mte_status;
            if (en_mte_fault_addr) mte_fault_addr <= s_tag ? tag_fault_addr : csr_new_val;
        end
    end

    // Exception vector: guarded exception -> guarded handler (Phase 6); normal exception or
    // nested-guarded (double) fault -> mtvec BASE; an interrupt in vectored mode -> BASE +
    // 4 * code (never under G). irq_take is early, so this stays off the fault path.
    assign exc_pc    = (G_on && !GT_on) ? gxf_tvec
                     : ((irq_take & vec_on) ? {mtvec[31:6], irq_cause[3:0], 2'b00} : mtvec);
    assign ret_taken = is_mret || is_genter || (is_gexit & G_on) || (is_gret & GT_on);
    always_comb begin
        if (is_mret)
            ret_pc = mepc;
        else if (is_genter)
            ret_pc = gxf_vec;
        else if (is_gexit & G_on)
            ret_pc = gxf_ret_pc;
        else if (is_gret & GT_on)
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
        $past(aprr[31]) |-> ((aprr_all & ~$past(aprr_all)) == 48'b0));     // aprr1..3 too
    // PMP locks (every entry): a locked config byte doesn't change, nor does a locked
    // pmpaddr (its own entry locked, or the base of a locked TOR entry above it).
    for (genvar i = 0; i < 16; i++) begin : g_pmp_lock_sva
        assert property (@(posedge clk) disable iff (reset)
            $past(pmpcfg_m[8*i+7]) |-> (pmpcfg_m[8*i +: 8] == $past(pmpcfg_m[8*i +: 8])));
        assert property (@(posedge clk) disable iff (reset)
            $past(pmpaddr_locked[i]) |-> (pmpaddr_m[i] == $past(pmpaddr_m[i])));
    end
    assert property (@(posedge clk) disable iff (reset)
        $past(sprr[30]) |-> (sprr == $past(sprr)));                     // whole register frozen
    assert property (@(posedge clk) disable iff (reset)
        $past(protect_on) |-> (gxf_vec == $past(gxf_vec)));            // call gate frozen
    assert property (@(posedge clk) disable iff (reset)
        $past(protect_on) |-> protect_on);                            // PROTECT sticky

    // Phase 6: G rises ONLY on genter (which always lands at the frozen gxf_vec). The
    // MRET-restores-G path is gone, so plain M-mode can never choose the PC at which G
    // becomes 1 (closes audit A1).
    assert property (@(posedge clk) disable iff (reset)
        $rose(G_on) |-> $past(is_genter));
    // G falls on gexit, an MRET executed by guarded code, or a nested-guarded (double) fault.
    assert property (@(posedge clk) disable iff (reset)
        $fell(G_on) |-> ($past(is_gexit) || $past(is_mret) || $past(exc_valid)));

    // B1: a PAC/AUT or RV32M stall must not move any architectural trap state -- the frozen
    // instruction has not retired, so committing a trap mid-stall corrupts saved state.
    // (Legit AUT-fail traps fire on the qarma_valid cycle, where stall is already 0.)
    assert property (@(posedge clk) disable iff (reset)
        $past(stall) |-> (priv_mode == $past(priv_mode)
                       && mstatus   == $past(mstatus)
                       && mepc      == $past(mepc)
                       && mcause    == $past(mcause)
                       && G_on         == $past(G_on)
                       && GT_on        == $past(GT_on)
                       && gxf_epc   == $past(gxf_epc)
                       && gxf_cause == $past(gxf_cause)
                       && gxf_tval  == $past(gxf_tval)));

    // SVA (Phase 6): guarded exceptions self-handle and never disturb kernel trap state.
    assert property (@(posedge clk) disable iff (reset)
        (exc_valid & G_on & ~GT_on & ~stall) |=> (G_on && GT_on && (pc_current == $past(gxf_tvec))
            && $stable(mepc) && $stable(mcause) && $stable(mstatus)));
    // gret resumes the faulted guarded code at gxf_epc, still guarded, ending the GT context.
    assert property (@(posedge clk) disable iff (reset)
        (is_gret & GT_on & ~stall) |=> (G_on && !GT_on && (pc_current == $past(gxf_epc))));
    // A nested guarded fault is terminal: drops out of guard with the double-fault cause.
    assert property (@(posedge clk) disable iff (reset)
        (exc_valid & G_on & GT_on & ~stall) |=> (!G_on && !GT_on && (mcause == {27'b0, CAUSE_GXF_DOUBLE})));
    // The guarded trap vector is frozen once PROTECT is set (like gxf_vec).
    assert property (@(posedge clk) disable iff (reset)
        $past(protect_on) |-> (gxf_tvec == $past(gxf_tvec)));
    // Sdtrig: a guarded exception (and gret) leaves tcontrol alone, so the kernel can't read
    // that guarded code took a trap.
    assert property (@(posedge clk) disable iff (reset)
        (exc_valid && go && g_trap) |=> ($stable(tc_mte) && $stable(tc_mpte)));
    assert property (@(posedge clk) disable iff (reset)
        (!exc_valid && go && s_gret) |=> ($stable(tc_mte) && $stable(tc_mpte)));
    // Zfinx: guarded code never touches the kernel's fcsr, starts with a clear one, and an
    // instruction that traps (or is interrupted) raises no flags.
    assert property (@(posedge clk) disable iff (reset)
        G_on |=> ($stable(fflags_b0) && $stable(frm_b0)));
    assert property (@(posedge clk) disable iff (reset)
        $rose(G_on) |-> (fflags_b1 == 5'b0 && frm_b1 == 3'b0));
    assert property (@(posedge clk) disable iff (reset)
        exc_valid |=> ($stable(fflags_b0) && $stable(fflags_b1)));
endmodule
