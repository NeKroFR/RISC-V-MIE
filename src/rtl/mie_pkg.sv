// mie_pkg — shared constants for the Memory Integrity Enforcement continuation.
// Centralizes trap causes, custom CSR addresses, and small helpers reused across
// PMP/KTRR/PAC today and MTE/EMTE/APRR/SPRR/GXF as they land. See devdocs/CONVENTIONS.md
// for the authoritative tables this package mirrors.
package mie_pkg;

    // Trap causes (existing + reserved custom range 24-31)
    localparam logic [4:0] CAUSE_INSTR_MISALIGN = 5'd0; // instruction-address-misaligned (audit F9)
    localparam logic [4:0] CAUSE_IFETCH = 5'd1;
    localparam logic [4:0] CAUSE_ILLEGAL = 5'd2;
    localparam logic [4:0] CAUSE_EBREAK = 5'd3;
    localparam logic [4:0] CAUSE_LOAD_MISALIGN = 5'd4;  // load-address-misaligned (audit F8)
    localparam logic [4:0] CAUSE_LOAD = 5'd5;
    localparam logic [4:0] CAUSE_STORE_MISALIGN = 5'd6; // store-address-misaligned (audit F8)
    localparam logic [4:0] CAUSE_STORE = 5'd7;
    localparam logic [4:0] CAUSE_ECALL_U = 5'd8;
    localparam logic [4:0] CAUSE_ECALL_M = 5'd11;
    localparam logic [4:0] CAUSE_PAC = 5'd18;
    localparam logic [4:0] CAUSE_KTRR = 5'd24;
    localparam logic [4:0] CAUSE_MTE = 5'd25;   // MTE/EMTE synchronous tag fault (Phase 2)
    localparam logic [4:0] CAUSE_PERM = 5'd26;  // APRR/SPRR permission-overlay fault (Phase 3/4)
    localparam logic [4:0] CAUSE_GXF_DOUBLE = 5'd27; // nested guarded exception (Phase 6, terminal)

    // Custom machine CSR addresses (free space 0x7CB-0x7FF)
    localparam logic [11:0] CSR_MTE_CTRL = 12'h7CB;
    localparam logic [11:0] CSR_MTE_SEED = 12'h7CC;
    localparam logic [11:0] CSR_MTE_STATUS = 12'h7CD;
    localparam logic [11:0] CSR_MTE_FAULT_ADDR = 12'h7CE;
    localparam logic [11:0] CSR_APRR = 12'h7CF;
    localparam logic [11:0] CSR_SPRR = 12'h7D0;
    // APRR masks for PMP entries 4-7, 8-11, 12-15 (with more than 4 entries)
    localparam logic [11:0] CSR_APRR1 = 12'h7D8;
    localparam logic [11:0] CSR_APRR2 = 12'h7D9;
    localparam logic [11:0] CSR_APRR3 = 12'h7DA;

    // Physical PMP entries for PMP_ENTRIES = n: 4, 8 or 16 (the match tree wants a power of
    // two; entries past n are tied OFF).
    function automatic int pmp_np(input int n);
        return (n <= 4) ? 4 : ((n <= 8) ? 8 : 16);
    endfunction
    localparam logic [11:0] CSR_GXF_VEC = 12'h7D1;
    localparam logic [11:0] CSR_GXF_RET = 12'h7D2;
    localparam logic [11:0] CSR_GXF_CTRL = 12'h7D3;
    // Phase 6 (GXF guarded exceptions): guarded trap vector + saved EPC/cause/tval.
    localparam logic [11:0] CSR_GXF_TVEC = 12'h7D4;
    localparam logic [11:0] CSR_GXF_EPC = 12'h7D5;
    localparam logic [11:0] CSR_GXF_CAUSE = 12'h7D6;
    localparam logic [11:0] CSR_GXF_TVAL = 12'h7D7;
    // Sdtrig (debug spec 1.0, trigger module): standard addresses.
    localparam logic [11:0] CSR_TSELECT  = 12'h7A0;
    localparam logic [11:0] CSR_TDATA1   = 12'h7A1;
    localparam logic [11:0] CSR_TDATA2   = 12'h7A2;
    localparam logic [11:0] CSR_TDATA3   = 12'h7A3;
    localparam logic [11:0] CSR_TINFO    = 12'h7A4;
    localparam logic [11:0] CSR_TCONTROL = 12'h7A5;

    // MTE pointer tag: bits [27:24] of a DMEM pointer (slack in the fixed memory map,
    // see devdocs/CONVENTIONS.md "Memory map"). Stripped before decode when MTE is enabled.
    localparam logic [31:0] MTE_TAG_MASK = 32'h0F00_0000;

    // Half-open range check: base <= a < limit. Used by KTRR.
    function automatic logic range_hit(input logic [31:0] a, input logic [31:0] base, input logic [31:0] limit);
        return (a >= base) && (a < limit);
    endfunction

    // CSR addresses this core recognizes; anything else traps illegal (audit F11) instead of
    // reading 0 / swallowing the write, so absent optional CSRs (counters, triggers) can't
    // masquerade as present. Includes the mandatory M-mode CSRs whose value is fixed here
    // (misa from the configuration; mie, mip, m*id read 0) -- those must not trap. Mirror the
    // csr_unit read mux.
    // A feature built without (v2 config parameters) has no CSRs: they trap like any other
    // unknown address, so software can't mistake the feature for present.
    function automatic logic is_known_csr(input logic [11:0] addr, input int pmp_n,
                                          input logic pac, input logic ktrr, input logic mte,
                                          input logic aprr, input logic sprr, input logic gxf,
                                          input logic zicntr, input logic zkr,
                                          input logic sdtrig, input logic zfinx);
        return (addr == 12'h300) || (addr == 12'h301)      // mstatus, misa
             || (addr == 12'h304) || (addr == 12'h305)      // mie, mtvec
             || (addr >= 12'h340 && addr <= 12'h344)         // mscratch, mepc, mcause, mtval, mip
             || (addr >= 12'h3A0 && addr < 12'(12'h3A0 + (pmp_n + 3) / 4)) // pmpcfg0..3
             || (addr >= 12'h3B0 && addr < 12'(12'h3B0 + pmp_n)) // pmpaddr0..pmp_n-1
             || (pac  && addr >= 12'h7C0 && addr <= 12'h7C7) // PAC keys
             || (ktrr && addr >= 12'h7C8 && addr <= 12'h7CA) // KTRR base/limit/lock
             || (mte  && addr >= CSR_MTE_CTRL && addr <= CSR_MTE_FAULT_ADDR)
             || (aprr && addr == CSR_APRR)
             || (aprr && addr >= CSR_APRR1 && addr < 12'(CSR_APRR1 + (pmp_n - 1) / 4)) // aprr1..3
             || (sprr && addr == CSR_SPRR)
             || (gxf  && addr >= CSR_GXF_VEC && addr <= CSR_GXF_TVAL)
             || (zicntr && (addr == 12'h306                         // mcounteren
                            || addr == 12'h320                      // mcountinhibit
                            || addr == 12'hB00 || addr == 12'hB02   // mcycle, minstret
                            || addr == 12'hB80 || addr == 12'hB82   // mcycleh, minstreth
                            || (addr >= 12'hC00 && addr <= 12'hC02) // cycle, time, instret
                            || (addr >= 12'hC80 && addr <= 12'hC82)))
             || (zkr && (addr == 12'h015                           // seed
                         || addr == 12'h747 || addr == 12'h757))     // mseccfg, mseccfgh
             || (sdtrig && addr >= CSR_TSELECT && addr <= CSR_TCONTROL)   // tselect..tcontrol
             || (zfinx && addr >= 12'h001 && addr <= 12'h003)             // fflags, frm, fcsr
             || (addr >= 12'hF11 && addr <= 12'hF14);        // mvendorid, marchid, mimpid, mhartid
    endfunction

    // GXF (Phase 5): the guarded-only CSR set -- normally M-mode-accessible, but once
    // gxf_ctrl.PROTECT is set, access from outside a guarded context (G=0) is illegal.
    // Includes the PMP base and mte_seed, not just the overlays, so a post-PROTECT kernel
    // can't rewrite an unlocked PMP entry or reseed the tag RNG (audit F3).
    // The CSRs of PMP entries 4-15 (pmpcfg1-3, pmpaddr4-15, aprr1-3) are guarded where they
    // exist; where they don't they stay unknown CSRs (illegal instruction), as before.
    function automatic logic is_guarded_csr(input logic [11:0] addr, input int pmp_n,
                                            input bit aprr);
        return (addr >= 12'h7C0 && addr <= 12'h7C7)  // PAC keys
             || (addr == 12'h7CA)                     // ktrr_lock
             || (addr == 12'h3A0)                     // pmpcfg0
             || (addr >= 12'h3B0 && addr <= 12'h3B3)  // pmpaddr0-3
             || (addr >= 12'h3A1 && addr < 12'(12'h3A0 + (pmp_n + 3) / 4))  // pmpcfg1-3
             || (addr >= 12'h3B4 && addr < 12'(12'h3B0 + pmp_n))           // pmpaddr4-15
             || (addr == CSR_MTE_CTRL)
             || (addr == CSR_MTE_SEED)
             || (addr == CSR_APRR)
             || (aprr && addr >= CSR_APRR1 && addr < 12'(CSR_APRR1 + (pmp_n - 1) / 4)) // aprr1-3
             || (addr == CSR_SPRR)
             // gxf_ret holds genter's saved return PC + priv. It has no software write path,
             // and after PROTECT plain M-mode can't read it either: like the other GXF state
             // it has no use outside the guarded context (defence in depth; it only ever holds
             // the M-mode kernel's own genter site, so this is not a confidentiality fix).
             // genter/gexit use it in hardware, not through a CSR op.
             || (addr == CSR_GXF_RET)
             || (addr >= CSR_GXF_TVEC && addr <= CSR_GXF_TVAL); // guarded trap CSRs (Phase 6)
    endfunction

endpackage
