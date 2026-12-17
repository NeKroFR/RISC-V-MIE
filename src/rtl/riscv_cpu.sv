module riscv_cpu
    import mie_pkg::*;
#(
    // v2 configuration (devdocs/phases/phase-v2-1-config.md). Defaults build every feature.
    // A feature built without has its opcodes decode illegal (cause 2), its CSRs trap as
    // unknown, its state tied to its reset value and its fault never firing.
    parameter bit ENABLE_M    = 1'b1,   // RV32M multiply/divide
    parameter bit ENABLE_PAC  = 1'b1,   // pointer authentication (custom-0, keys 0x7C0-0x7C7)
    parameter bit ENABLE_KTRR = 1'b1,   // kernel text read-only region (0x7C8-0x7CA)
    parameter int PMP_ENTRIES = 4,      // physical memory protection entries, 0..16
    parameter bit ENABLE_MTE  = 1'b1,   // memory tagging (custom-1, 0x7CB-0x7CE)
    parameter bit ENABLE_EMTE = 1'b1,   // sync/strict/poison tagging (needs MTE)
    parameter bit ENABLE_APRR = 1'b1,   // per-entry permission overlay (needs PMP)
    parameter bit ENABLE_SPRR = 1'b1,   // permission-index remap (needs PMP)
    parameter bit ENABLE_GXF  = 1'b1,   // guarded execution (custom-2, 0x7D1-0x7D7)
    parameter bit ENABLE_ZIFENCEI = 1'b1,   // FENCE.I (a no-op here: no instruction cache)
    parameter bit ENABLE_ZICNTR   = 1'b1,   // cycle/time/instret counters (+ mcycle, minstret)
    parameter bit ENABLE_IRQ      = 1'b1,   // machine interrupts (mie/mip, the irq pins), WFI
    parameter bit ENABLE_A        = 1'b1,   // atomics: LR/SC (Zalrsc) and AMOs (Zaamo), word only
    parameter bit ENABLE_ZBA      = 1'b1,   // address generation: sh1add/sh2add/sh3add
    parameter bit ENABLE_ZBB      = 1'b1,   // basic bit manipulation (clz, cpop, min/max, rotates, ...)
    parameter bit ENABLE_ZBS      = 1'b1,   // single-bit ops: bset/bclr/binv/bext (+ immediates)
    parameter bit ENABLE_C        = 1'b1,   // compressed instructions (Zca): IALIGN 16
    parameter bit ENABLE_ZKR      = 1'b1,   // entropy source: the seed CSR (es_* pins), mseccfg.USEED
    parameter bit ENABLE_SDTRIG   = 1'b1,   // two address triggers (tselect..tcontrol), breakpoint only
    parameter bit ENABLE_ZFINX    = 1'b1    // single-precision FP in the integer registers, fcsr
) (
    input logic clk,
    input logic reset,
    output logic [31:0] pc,
    // Instruction memory: the word holding pc (pc[31:2]) and the word after it (pc[31:2] + 1,
    // for a 32-bit instruction that starts at pc[1] = 1 with compressed code). Unused
    // without ENABLE_C.
    input logic [31:0] instr,
    input logic [31:0] instr_next,
    output logic [31:0] mem_addr,
    output logic [31:0] mem_wdata,
    input logic [31:0] mem_rdata,
    output logic [3:0] mem_be,
    // A load commits this cycle: no trap, no redirect, no stall. For read side effects in the
    // memory system (UART RX consume): a refused load (PMP/KTRR/MTE/misaligned/...) must
    // not have one.
    output logic       mem_re,
    // Machine interrupt lines, level-sensitive, synchronous to clk, and the platform timer
    // (read by the time CSR). The SoC drives them (Top: a CLINT and the UART). Unused
    // without ENABLE_IRQ.
    input  logic        irq_msip,   // software interrupt pending
    input  logic        irq_mtip,   // timer interrupt pending (mtime >= mtimecmp)
    input  logic        irq_meip,   // external interrupt pending
    input  logic [63:0] mtime,
    // Entropy source (Zkr seed CSR): the SoC's state (00 BIST, 01 WAIT, 10 ES16, 11 DEAD) and 16
    // bits valid in ES16; es_take pulses when an instruction consumed them. Unused without
    // ENABLE_ZKR.
    input  logic [1:0]  es_opst,
    input  logic [15:0] es_entropy,
    output logic        es_take
);
    // Configuration checks: a nonsensical combination stops elaboration, in every tool.
    if (ENABLE_EMTE && !ENABLE_MTE) begin : g_cfg_emte
        $fatal(1, "riscv_cpu: ENABLE_EMTE needs ENABLE_MTE");
    end
    if ((ENABLE_APRR || ENABLE_SPRR) && PMP_ENTRIES == 0) begin : g_cfg_overlay
        $fatal(1, "riscv_cpu: ENABLE_APRR/ENABLE_SPRR need PMP_ENTRIES > 0");
    end
    if (PMP_ENTRIES < 0 || PMP_ENTRIES > 16) begin : g_cfg_pmp
        $fatal(1, "riscv_cpu: PMP_ENTRIES must be 0..16");
    end

    logic [31:0] pc_next, pc_plus4, pc_target;
    logic [31:0] insn;       // the instruction that executes (expanded if compressed)
    logic        is_c;       // a 16-bit instruction (C)
    logic        straddle;   // a 32-bit instruction across a word boundary (C)
    logic        rvc_illegal;   // a reserved / non-Zca 16-bit encoding (C): cause 2
    logic [31:0] rd1, rd2, imm_ext, src_b, alu_result;
    logic [4:0] alu_ctrl;
    logic reg_write, alu_src, branch, jump, jalr, is_store;
    logic [3:0] result_src;
    logic taken;
    logic [31:0] result;
    logic [31:0] load_val;
    logic [31:0] store_data;

    // Trap / CSR
    logic [3:0] trap_cause;
    logic [4:0] trap_cause_merged;  // widened to fit PAC cause 18
    logic [31:0] trap_val;
    logic is_mret;
    logic is_csr;
    logic trap_taken;
    logic [31:0] trap_pc;
    logic [31:0] exc_pc, ret_pc;
    logic        ret_taken;
    logic [31:0] csr_rdata;
    logic [31:0] csr_wdata;
    logic [1:0] priv_mode, data_priv;

    // PMP
    localparam int NPP = pmp_np(PMP_ENTRIES);   // physical PMP entries (4, 8 or 16)
    logic [8*NPP-1:0] pmpcfg;
    logic [32*NPP-1:0] pmpaddr;
    logic        pmp_instr_fault, pmp_instr_fault_hi;
    logic        pmp_load_fault;
    logic        pmp_store_fault;
    logic        is_load;

    // KTRR
    logic [31:0] ktrr_base, ktrr_limit;
    logic        ktrr_locked;
    logic        ktrr_fault;

    // APRR
    logic [3*NPP-1:0] aprr_mask;
    logic        perm_overlay;
    logic        pmp_data_fault, load_overlay, store_overlay;

    // SPRR
    logic [31:0] sprr;

    // GXF
    logic        is_genter, is_gexit, is_gret;
    logic        gxf_g, gxf_gt, gxf_protect;
    logic        gxf_illegal;

    // MTE
    logic        is_irg, is_stg, is_ldg;
    logic [31:0] mte_ctrl;
    logic [31:0] mte_seed_new;
    logic        mte_seed_we;
    logic        tag_async_set, tag_sync_fault, tag_is_store;
    logic [3:0]  mem_tag, rand_tag;
    logic [31:0] irg_result, ldg_result;

    // PAC / QARMA
    logic        is_pac;
    logic        is_aut;
    logic        pac_is_da;
    logic        qarma_start, qarma_valid, qarma_busy;
    logic [63:0] qarma_result;
    logic [127:0] pac_ia_key, pac_da_key, pac_key_selected;
    logic [31:0] rd3;                  // reg[rd] readback for AUT comparison
    logic        pac_auth_fail;

    // M-extension (iterative, on the stall path)
    logic        is_muldiv;
    logic        muldiv_start, muldiv_valid, muldiv_busy;
    logic [31:0] muldiv_result;
    assign muldiv_start = is_muldiv & ~muldiv_busy;

    // Zfinx (multi-cycle, on the stall path; 0 without ENABLE_ZFINX)
    logic        is_fp, fpu_valid, fpu_busy;
    logic [4:0]  fp_op, fpu_flags;
    logic [2:0]  frm;
    logic [31:0] fpu_result;

    assign is_aut       = is_pac & insn[25];   // funct7[0]: 0=sign, 1=auth
    assign pac_is_da    = insn[12];            // funct3[0]: 0=IA key, 1=DA key
    assign pac_key_selected = pac_is_da ? pac_da_key : pac_ia_key;
    // A fetch-faulted instruction never existed: it traps in one cycle whatever its bits
    // decode as, and starts no unit (else the trap's latency would tell what the denied word
    // is, an M-mode WFI word would hang, and an orphaned run would feed the next PAC/MUL).
    // An execute breakpoint (Sdtrig) is the same: the instruction never runs.
    logic f_ifetch;   // fetch fault (fault tiers, below)
    logic f_bpx;      // execute breakpoint (triggers, below)
    logic f_bpd;      // load/store breakpoint (triggers, below)
    logic f_front;    // either: the instruction neither stalls nor starts a unit
    assign f_front      = f_bpx | f_ifetch;
    assign qarma_start  = is_pac & ~qarma_busy & ~f_front;
    assign pac_auth_fail = is_aut & qarma_valid & (qarma_result[31:0] != rd3);

    // Stall the whole pipeline while a multi-cycle unit is running (QARMA for PAC,
    // muldiv_unit for RV32M, fpu_unit for Zfinx).
    logic stall;
    // WFI waits here until an interrupt is pending and enabled in mie (is_wfi needs IRQ).
    logic is_wfi, wfi_wake, irq_take;
    logic is_lr, is_sc, is_amo;   // A extension (0 without ENABLE_A)
    assign stall = ((is_pac & ~qarma_valid) | (is_muldiv & ~muldiv_valid) | (is_wfi & ~wfi_wake)
                    | (is_fp & ~fpu_valid))
                   & ~f_front;

    // Fetch. With C (IALIGN 16) an instruction can start at pc[1] = 1: its low half is then
    // the upper half of `instr`, and a 32-bit one's high half is the lower half of
    // `instr_next` (it straddles two words). A 16-bit instruction is expanded to its 32-bit
    // form in front of decode; `insn` is what executes, everywhere below.
    if (ENABLE_C) begin : g_rvc
        logic [31:0] fetch_raw;
        assign fetch_raw = pc[1] ? {instr_next[15:0], instr[31:16]} : instr;
        assign is_c      = fetch_raw[1:0] != 2'b11;
        assign straddle  = pc[1] & ~is_c;
        rvc_expand rvc (.raw(fetch_raw), .x(insn), .illegal(rvc_illegal));
    end else begin : g_no_rvc
        assign is_c        = 1'b0;
        assign straddle    = 1'b0;
        assign insn        = instr;
        assign rvc_illegal = 1'b0;
    end

    // PC. pc_plus4 is the next sequential pc (and the link address): +2 after a 16-bit
    // instruction.
    assign pc_plus4 = pc + (is_c ? 32'd2 : 32'd4);
    assign pc_target = jalr ? ((rd1 + imm_ext) & ~32'b1) : (pc + imm_ext);

    logic pc_src;
    assign pc_src = jump | taken;

    always_ff @(posedge clk) begin
        if (reset) pc <= 32'h0;
        else if (!stall) pc <= pc_next;
    end

    // Trap overrides branch/jump; an exception overrides the instruction's own redirect
    // (mret/genter/gexit/gret). Same as trap_taken ? trap_pc : ..., but ordered so the late
    // exc_valid (end of the fault merge) is the LAST mux into pc_next (perf C1).
    logic [31:0] pc_seq;
    assign pc_seq  = ret_taken ? ret_pc : (pc_src ? pc_target : pc_plus4);
    assign pc_next = exc_valid ? exc_pc : pc_seq;

    // Immediate decode
    always_comb begin
        case (insn[6:0])
            7'b0000011, 7'b0010011, 7'b1100111: // I-type (loads, ALU, jalr)
                imm_ext = {{20{insn[31]}}, insn[31:20]};
            7'b0100011: // S-type
                imm_ext = {{20{insn[31]}}, insn[31:25], insn[11:7]};
            7'b1100011: // B-type
                imm_ext = {{19{insn[31]}}, insn[31], insn[7], insn[30:25], insn[11:8], 1'b0};
            7'b1101111: // J-type
                imm_ext = {{11{insn[31]}}, insn[31], insn[19:12], insn[20], insn[30:21], 1'b0};
            7'b0010111, 7'b0110111: // U-type (auipc, lui)
                imm_ext = {insn[31:12], 12'b0};
            default: imm_ext = 32'b0;
        endcase
    end

    controller #(
        .ENABLE_M(ENABLE_M), .ENABLE_PAC(ENABLE_PAC), .ENABLE_MTE(ENABLE_MTE), .ENABLE_GXF(ENABLE_GXF),
        .ENABLE_ZIFENCEI(ENABLE_ZIFENCEI), .ENABLE_IRQ(ENABLE_IRQ), .ENABLE_A(ENABLE_A),
        .ENABLE_ZBA(ENABLE_ZBA), .ENABLE_ZBB(ENABLE_ZBB), .ENABLE_ZBS(ENABLE_ZBS), .ENABLE_ZFINX(ENABLE_ZFINX)
    ) ctrl (
        .opcode(insn[6:0]),
        .funct3(insn[14:12]),
        .funct7(insn[31:25]),
        .funct12(insn[31:20]),
        .rs1_rd_zero((insn[19:15] == 5'b0) && (insn[11:7] == 5'b0)),
        .reg_write(reg_write),
        .result_src(result_src),
        .is_store(is_store),
        .alu_src(alu_src),
        .alu_ctrl(alu_ctrl),
        .branch(branch),
        .jump(jump),
        .jalr(jalr),
        .trap_cause(trap_cause),
        .is_mret(is_mret),
        .is_csr(is_csr),
        .is_pac(is_pac),
        .is_muldiv(is_muldiv),
        .is_irg(is_irg),
        .is_stg(is_stg),
        .is_ldg(is_ldg),
        .is_genter(is_genter),
        .is_gexit(is_gexit),
        .is_gret(is_gret),
        .is_wfi(is_wfi),
        .is_lr(is_lr),
        .is_sc(is_sc),
        .is_amo(is_amo),
        .frm(frm),
        .is_fp(is_fp),
        .fp_op(fp_op),
        .priv_mode(priv_mode)
    );

    // GXF: a guarded-only CSR touched from outside a guarded context (once PROTECT is
    // set), gexit while not guarded, gret outside a guarded-trap context, or a nested
    // (G=1) genter, is illegal(2). genter's M-mode gate is in controller.sv. When G=1 an
    // illegal here becomes a guarded exception (routed to gxf_tvec, not the kernel).
    assign gxf_illegal = (is_gexit & ~gxf_g)
                        | (is_gret  & ~gxf_gt)
                        | (is_genter & gxf_g)
                        | (is_csr & gxf_protect & ~gxf_g & is_guarded_csr(insn[31:20], PMP_ENTRIES, ENABLE_APRR));

    // Access to a CSR this core does not implement is illegal(2), not a silent read-0 /
    // swallowed-write (audit F11) -- otherwise absent registers (misa, mie/mip, counters,
    // triggers) would masquerade as present.
    logic csr_unimpl;
    // Read-only CSRs (address bits [11:10] = 11) can't be written: CSRRW/CSRRWI always write,
    // CSRRS/CSRRC(I) only with a nonzero rs1 / uimm. Writing one is illegal, not ignored.
    // Whether a CSR instruction writes: CSRRW/CSRRWI always, CSRRS/CSRRC(I) only with a nonzero
    // rs1 / uimm. A pure read (csrr = csrrs rd, csr, x0) has no write side effects at all.
    logic csr_writes;
    assign csr_writes = (insn[13:12] == 2'b01) | (insn[19:15] != 5'b0);
    // Zicntr: U-mode reads cycle/time/instret (0xC00-0xC02, 0xC80-0xC82) only with the
    // matching mcounteren bit; without it the access is illegal.
    // (0xC03/0xC83, index 3, are unknown CSRs and trap anyway; the 4th enable bit is 0.)
    logic [2:0] mcounteren;
    logic [3:0] cnt_en;
    logic       csr_cnt_denied;
    assign cnt_en = {1'b0, mcounteren};
    assign csr_cnt_denied = is_csr & (priv_mode == 2'b00)
                          & ((insn[31:24] == 8'hC0) | (insn[31:24] == 8'hC8))
                          & (insn[23:22] == 2'b00) & ~cnt_en[insn[21:20]];
    logic csr_ro_write;
    assign csr_ro_write = is_csr & (insn[31:30] == 2'b11) & csr_writes;
    // Zkr: seed must be accessed with a write (csrrw, or csrrs/c with a nonzero source), so a
    // plain read can't consume entropy; U-mode only with mseccfg.USEED.
    logic mseccfg_useed, csr_seed_denied;
    assign csr_seed_denied = ENABLE_ZKR & is_csr & (insn[31:20] == 12'h015)
                           & (~csr_writes | ((priv_mode == 2'b00) & ~mseccfg_useed));
    assign csr_unimpl = csr_ro_write | (is_csr & ~is_known_csr(insn[31:20], PMP_ENTRIES, ENABLE_PAC, ENABLE_KTRR,
                                                ENABLE_MTE, ENABLE_APRR, ENABLE_SPRR, ENABLE_GXF,
                                                ENABLE_ZICNTR, ENABLE_ZKR, ENABLE_SDTRIG, ENABLE_ZFINX))
                      | csr_cnt_denied | csr_seed_denied;

    assign is_load = (insn[6:0] == 7'b0000011) | is_lr;   // LR.W is a word load

    // Dedicated address adder (perf C5): rs1 + the memory-op immediate, selected by opcode
    // bits alone -- custom-1 MTE ops (insn[3]=1) use rs1 only, stores (insn[5]=1) the
    // S-immediate, loads the I-immediate. Equal to the ALU's add on every memory op (asserted
    // below), but skips the controller decode, the src_b mux and the ALU's result select, so
    // the address -- and the PMP/KTRR/MTE checks and the fault merge behind it -- arrive
    // sooner. On a non-memory instruction the value differs from alu_result, but nothing
    // consumes it there: PMP/KTRR/misalign/MTE/STG checks, trap_val's data tier and the
    // memory port are all gated by is_load/is_store/is_stg/is_ldg.
    logic        is_memop;
    logic [31:0] agu_imm, agu_addr;
    assign is_memop = (insn[6:0] == 7'b0000011) | (insn[6:0] == 7'b0100011)
                    | (insn[6:0] == 7'b0101011) | (ENABLE_A && insn[6:0] == 7'b0101111);
    assign agu_imm  = insn[3] ? 32'b0
                    : insn[5] ? {{20{insn[31]}}, insn[31:25], insn[11:7]}
                    :            {{20{insn[31]}}, insn[31:20]};
    assign agu_addr = rd1 + agu_imm;

    // Effective data address: the AGU sum with the MTE pointer tag stripped when enabled and
    // the base register points into the upper half, where DMEM is (like Arm's TBI per half).
    // Below 0x8000_0000 every bit decodes, so the CLINT (0x0200_xxxx, bit 25 set) and any
    // other device stay reachable with MTE on instead of aliasing IMEM. The base, not the
    // sum, picks the half: rd1[31] is early, so the gate costs no depth, and the two differ
    // only when the offset carries across bit 31, where bits 30:24 are all ones (unmapped
    // 0x7FFF_Fxxx either way) or all zeros (nothing to strip). Identity at reset.
    logic mte_en, mte_strip;
    logic [31:0] data_addr_eff;
    assign mte_en    = mte_ctrl[0];
    assign mte_strip = mte_en & rd1[31];

    assign data_addr_eff = mte_strip ? (agu_addr & ~mie_pkg::MTE_TAG_MASK) : agu_addr;

    // Sdtrig: two mcontrol6 address triggers (csr_unit holds them). A trigger is armed in the
    // current mode by its m bit (and tcontrol.mte) or its u bit; execute compares pc, load and
    // store compare the access address PMP checks (after the MTE strip); equal compares all 32
    // bits, NAPOT the bits above the range (tdata2's trailing ones and the 0 above them; bit
    // 31 always). Nothing fires while G = 1: a kernel-set trigger must not see guarded code.
    // The fired tiers (f_bpx, f_bpd) trap with cause 3 before the instruction does anything.
    logic [1:0]  tr_exec, tr_load, tr_store, tr_m, tr_u, tr_napot;
    logic [63:0] tr_tdata2;
    logic        tr_mte;
    if (ENABLE_SDTRIG) begin : g_trig
        logic [1:0] t_ok, t_hx, t_hd;
        logic       t_ld, t_st;
        assign t_ld = is_load | is_amo;   // loads, LR, AMOs
        assign t_st = is_store;           // stores, SC, AMOs
        for (genvar i = 0; i < 2; i++) begin : g_t
            logic [31:0] t, mask;
            assign t      = tr_tdata2[32*i +: 32];
            // NAPOT: bit k is ignored iff bits k-1..0 of tdata2 are all ones (an AND prefix
            // tree; the same mask as t ^ (t + 1), without the adder).
            always_comb begin
                mask = {t[30:0], 1'b1};
                for (int l = 0; l < 5; l++)
                    mask = mask & ((mask << (1 << l)) | ((32'd1 << (1 << l)) - 32'd1));
                mask = mask & {1'b0, {31{tr_napot[i]}}};
            end
            assign t_ok[i] = (priv_mode == 2'b11) ? (tr_m[i] & tr_mte) : tr_u[i];
            assign t_hx[i] = tr_exec[i] & t_ok[i] & (((pc ^ t) & ~mask) == 32'b0);
            assign t_hd[i] = t_ok[i] & ((tr_load[i] & t_ld) | (tr_store[i] & t_st))
                           & (((data_addr_eff ^ t) & ~mask) == 32'b0);
        end
        assign f_bpx = ~gxf_g & (|t_hx);
        assign f_bpd = ~gxf_g & (|t_hd);
    end else begin : g_no_trig
        assign f_bpx = 1'b0;
        assign f_bpd = 1'b0;
    end

    // A2: STG recolors a granule -- like a store, it must have write permission to it (ARM
    // MTE requires write access for a tag store). Route STG through PMP's write check exactly
    // when it would commit a tag write (STG_EN set, target in DMEM); a denial faults (store /
    // overlay) and the ~trap_taken gate in mte_unit suppresses the recolor. STG stays U-legal;
    // its authority now equals a store's (M-mode still ignores RWX on unlocked entries).
    logic stg_wr;
    assign stg_wr = is_stg & mte_ctrl[3] & (data_addr_eff[31:16] == 16'h8000);

    mte_unit #(.ENABLE_EMTE(ENABLE_EMTE)) mte (
        .clk(clk),
        .reset(reset),
        .en(mte_ctrl[0]),
        .sync(mte_ctrl[1]),
        .strict(mte_ctrl[2]),
        .stg_en(mte_ctrl[3]),
        .seed(mte_seed_new),
        .seed_we(mte_seed_we),
        .data_addr_eff(data_addr_eff),
        .ptr_tag(agu_addr[27:24]),
        .is_load(is_load),
        .is_store(is_store),
        .is_stg(is_stg),
        .is_ldg(is_ldg),
        .is_irg(is_irg),
        .stall(stall),
        .trap_taken(trap_taken),
        .tag_sync_fault(tag_sync_fault),
        .tag_async_set(tag_async_set),
        .mem_tag(mem_tag),
        .rand_tag(rand_tag)
    );
    assign tag_is_store = is_store;
    assign irg_result = (alu_result & ~mie_pkg::MTE_TAG_MASK) | {4'b0, rand_tag, 24'b0};
    assign ldg_result = (alu_result & ~mie_pkg::MTE_TAG_MASK) | {4'b0, mem_tag, 24'b0};

    pmp_unit #(.NP(NPP), .FETCH_HI(ENABLE_C)) pmp (
        .pmpcfg(pmpcfg),
        .pmpaddr_bus(pmpaddr),
        .priv_mode(priv_mode),
        .data_priv(data_priv),
        .pc(pc),
        .pc_hi(pc_hi),
        .data_addr(data_addr_eff),
        .data_read(is_load),
        .data_write(is_store | stg_wr),   // A2: STG needs write permission to the granule
        .data_rmw(is_amo),                // an AMO also needs R (reported as a store fault)
        .aprr_mask(aprr_mask),
        .sprr_lut(sprr[23:0]),
        .sprr_en(sprr[31]),
        .pmp_instr_fault(pmp_instr_fault),
        .pmp_instr_fault_hi(pmp_instr_fault_hi),
        .pmp_load_fault(pmp_load_fault),
        .pmp_store_fault(pmp_store_fault),
        .perm_overlay(perm_overlay),
        .pmp_data_fault(pmp_data_fault),
        .load_overlay(load_overlay),
        .store_overlay(store_overlay)
    );

    // KTRR fault: stores to a locked KTRR range (cause 24; priority resolved in fault merge).
    // A1: once GXF PROTECT commits the guarded TCB, all of IMEM (code) is sealed too. This
    // closes the composition gap where GXF's guarantee silently depended on the integrator
    // remembering to KTRR-lock the guarded stub: any M-mode code may genter (jumping to the
    // frozen gxf_vec), so if the stub's instructions stayed writable a compromised kernel
    // could overwrite them and run arbitrary code at G=1. Post-PROTECT no store may modify
    // code, so the stub genter lands on -- and every other instruction -- is immutable.
    logic imem_store_sealed;
    assign imem_store_sealed = gxf_protect & is_store & (data_addr_eff[31:16] == 16'h0000);
    assign ktrr_fault = (ktrr_locked & is_store & range_hit(data_addr_eff, ktrr_base, ktrr_limit))
                      | imem_store_sealed;

    // Address-alignment and fetch-region checks (audit F8/F9/F12).
    logic        load_misaligned, store_misaligned, instr_addr_misaligned, fetch_region_fault;
    logic        exc_valid;   // an exception fired; distinct from cause value (cause 0 is valid)
    logic [1:0]  data_alo;
    assign data_alo = data_addr_eff[1:0];
    always_comb begin
        // A load/store must be naturally aligned to its width (F8): half on a 2-byte boundary,
        // word on a 4-byte boundary; a byte is always aligned. Otherwise trap 4 (load) / 6
        // (store) rather than silently returning/writing the wrong aligned word.
        load_misaligned  = 1'b0;
        store_misaligned = 1'b0;
        if (is_load) begin
            case (insn[14:12])
                3'b001, 3'b101: load_misaligned = data_alo[0]; // lh/lhu
                3'b010:         load_misaligned = |data_alo;   // lw
                default: ;                                     // lb/lbu
            endcase
        end
        if (is_store) begin
            case (insn[14:12])
                3'b001: store_misaligned = data_alo[0];        // sh
                3'b010: store_misaligned = |data_alo;          // sw
                default: ;                                     // sb
            endcase
        end
    end
    // Without C, IALIGN=32, so a taken jump/branch to a non-4-byte target is
    // instruction-address-misaligned (F9). Only bit 1 can offend (imms are even, jalr clears
    // bit 0), but check both for generality. With C (IALIGN=16) every target is aligned:
    // cause 0 can't happen.
    assign instr_addr_misaligned = pc_src & (ENABLE_C ? 1'b0 : (pc_target[1:0] != 2'b00));
    // Instruction fetch outside IMEM (0x0000_xxxx): no code lives elsewhere in this Harvard
    // map, so treat it as an instruction access fault instead of silently aliasing IMEM (F12).
    assign fetch_region_fault = (pc[31:16] != 16'h0000);
    // A straddling instruction's high half (pc + 2, the next word) is checked too: region
    // here, X in pmp_unit. A fault there is still cause 1, with mtval = pc + 2.
    logic [31:0] pc_hi;
    logic        fetch_lo_fault, fetch_hi_fault;
    assign pc_hi          = {pc[31:2] + 30'd1, 2'b00};
    assign fetch_lo_fault = pmp_instr_fault | fetch_region_fault;
    assign fetch_hi_fault = straddle & (pmp_instr_fault_hi | (pc_hi[31:16] != 16'h0000));

    // Named fault-tier conditions, highest to lowest priority, and the cumulative "some
    // higher tier is asserted" chain. Single source of truth for both the priority merge
    // below and its full-ladder SVA (audit B2), so the two can't drift.
    // Sdtrig adds two tiers (privileged-spec order): the execute breakpoint above everything
    // (f_bpx, tier 0) and the load/store breakpoint after the PAC tier (f_bpd, tier 4b).
    // Both are constant 0 without ENABLE_SDTRIG.
    logic f_imis, f_ctrl, f_pac, f_lmis, f_smis, f_ktrr, f_pload, f_pstore, f_mte;
    assign f_ifetch = fetch_lo_fault | fetch_hi_fault;
    assign f_imis   = instr_addr_misaligned;
    assign f_ctrl   = (|trap_cause) | gxf_illegal | csr_unimpl | rvc_illegal;   // controller trap / illegal (cause 2)
    assign f_pac    = pac_auth_fail;
    assign f_lmis   = load_misaligned;
    assign f_smis   = store_misaligned;
    assign f_ktrr   = ktrr_fault;
    assign f_pload  = pmp_load_fault;
    assign f_pstore = pmp_store_fault;
    assign f_mte    = tag_sync_fault;
    logic hi1, hi2, hi3, hi4, hi4b, hi5, hi6, hi7, hi8, hi9;  // hi_k = OR of tiers 0..k
    assign hi1  = f_bpx | f_ifetch;
    assign hi2  = hi1 | f_imis;
    assign hi3  = hi2 | f_ctrl;
    assign hi4  = hi3 | f_pac;
    assign hi4b = hi4 | f_bpd;
    assign hi5  = hi4b | f_lmis;
    assign hi6 = hi5 | f_smis;
    assign hi7 = hi6 | f_ktrr;
    assign hi8 = hi7 | f_pload;
    assign hi9 = hi8 | f_pstore;

    // Fault merge in the tier order named above, as a flat one-hot priority encoder (perf C1):
    // tier k wins iff it is asserted and no higher tier is (s_k = f_k & ~hi_{k-1}), and the
    // cause / trap value are AND-OR selects over the one-hot s_k. Same function as the
    // if/else ladder it replaced (`make equiv`), but the late-arriving tiers -- PMP load/store,
    // which hang off the data address through match/SPRR/APRR -- are now ~2 gates from the
    // merged outputs instead of rippling through every higher tier's mux. hi_k is ordered so
    // the latest tiers enter last. exc_valid is separate from the cause value because cause 0
    // (instr-misaligned) would otherwise alias the "no trap" sentinel.
    logic s_bpx, s_ifetch, s_imis, s_ctrl, s_pac, s_ktrr, s_pload, s_pstore, s_mte;
    assign s_bpx    = f_bpx;
    assign s_ifetch = f_ifetch & ~f_bpx;
    assign s_imis   = f_imis   & ~hi1;
    assign s_ctrl   = f_ctrl   & ~hi2;
    assign s_pac    = f_pac    & ~hi3;
    assign s_ktrr   = f_ktrr   & ~hi6;
    assign s_pload  = f_pload  & ~hi7;
    assign s_pstore = f_pstore & ~hi8;
    assign s_mte    = f_mte    & ~hi9;
    // exc_valid as a flat OR with the late data-side tiers entering last (perf C11): the
    // early tiers and the KTRR/MTE checks first, the PMP fault (built directly as load|store
    // in pmp_unit) at the final gate. Same function as hi9 | f_mte. The load/store breakpoint
    // is an address compare like KTRR's, so it joins there, not with the early tiers.
    logic exc_early;
    assign exc_early = hi4 | f_lmis | f_smis;
    // An interrupt (decided in csr_unit, from registers and pins: early) preempts the whole
    // instruction, so it joins exc_valid ahead of every fault; the synchronous merge above and
    // its cause are untouched (csr_unit records the interrupt cause instead).
    assign exc_valid = (irq_take | exc_early | (f_ktrr | f_bpd) | f_mte) | pmp_data_fault;

    logic [4:0] ctrl_cause, pload_cause, pstore_cause;
    assign ctrl_cause   = (|trap_cause) ? {1'b0, trap_cause} : CAUSE_ILLEGAL;
    assign pload_cause  = load_overlay  ? CAUSE_PERM : CAUSE_LOAD;    // perf C13: per-entry
    assign pstore_cause = store_overlay ? CAUSE_PERM : CAUSE_STORE;   // overlay bits from pmp
    // Cause, split at the early/late boundary (perf C13): the tiers up to PAC and the misaligned
    // ones settle early; the late ones (load/store breakpoint, KTRR, PMP load, PMP store, MTE:
    // all behind the data address) pick their cause through a short mux tree with the late
    // fault bits as selects, and exc_early (early) chooses between the two. The breakpoint
    // outranks the misaligned tiers, so it also selects inside the early side. Same function as
    // a flat AND-OR over the one-hot tiers: no fault => 0.
    logic [4:0] front_cause, mis_cause, late_cause;
    assign mis_cause   = f_bpd ? CAUSE_EBREAK : (f_lmis ? CAUSE_LOAD_MISALIGN : CAUSE_STORE_MISALIGN);
    assign front_cause = ({5{s_bpx}}    & CAUSE_EBREAK)        // execute breakpoint: cause 3
                       | ({5{s_ifetch}} & CAUSE_IFETCH)
                       | ({5{s_imis}}   & CAUSE_INSTR_MISALIGN)
                       | ({5{s_ctrl}}   & ctrl_cause)
                       | ({5{s_pac}}    & CAUSE_PAC)
                       | ({5{~hi4}}     & mis_cause);
    assign late_cause  = ((f_ktrr | f_bpd) | f_pload)
                       ? ((f_ktrr | f_bpd) ? (f_bpd ? CAUSE_EBREAK : CAUSE_KTRR) : pload_cause)
                       : (f_pstore ? pstore_cause : (f_mte ? CAUSE_MTE : 5'd0));
    assign trap_cause_merged = exc_early ? front_cause : late_cause;
    // The cause csr_unit records: an interrupt's code (decided early, from registers and pins)
    // rides on the early side of the same select, so it adds no depth after the late tiers.
    // trap_cause_merged stays the synchronous cause the tier SVAs check.
    logic [4:0] irq_cause, trap_cause_rec;
    assign trap_cause_rec = (exc_early | irq_take) ? (irq_take ? irq_cause : front_cause) : late_cause;

    // mtval: misaligned target for instr-misalign; faulting (effective) address for
    // data-address / PMP / KTRR / APRR / EMTE; the auth-failing pointer for PAC; 0 for the
    // controller tier. trap_val is only latched on exc_valid (into mtval or gxf_tval), and
    // every data tier reports the same address, so given an exception the value is decided by
    // the four early tiers alone: none of them => it was a data fault => the address. That
    // keeps the late PMP/KTRR/MTE faults out of trap_val entirely (perf C8). With no exception
    // the value is a don't-care (now the address; `make equiv` runs with NOMATCH=trap_val).
    // A load/store breakpoint is below hi4, so it reports the access address like the data
    // tiers; an execute breakpoint reports pc.
    logic t_bpx, t_ifetch, t_imis, t_pac, t_data;
    assign t_bpx    = f_bpx;
    assign t_ifetch = f_ifetch & ~f_bpx;
    assign t_imis   = f_imis & ~hi1;
    assign t_pac    = f_pac  & ~hi3;
    assign t_data   = ~hi4;
    assign trap_val = ({32{t_bpx}}    & pc)
                    | ({32{t_ifetch}} & (fetch_lo_fault ? pc : pc_hi))
                    | ({32{t_imis}}   & pc_target)
                    | ({32{t_pac}}    & rd1)          // the pointer that failed auth
                    | ({32{t_data}}   & data_addr_eff);

    // CSR write data: register value for CSRRW/S/C, zero-extended zimm for I-variants
    assign csr_wdata = insn[14] ? {27'b0, insn[19:15]} : rd1;

    csr_unit #(
        .ENABLE_M(ENABLE_M), .PMP_ENTRIES(PMP_ENTRIES), .NPP(NPP), .ENABLE_PAC(ENABLE_PAC), .ENABLE_KTRR(ENABLE_KTRR),
        .ENABLE_MTE(ENABLE_MTE), .ENABLE_EMTE(ENABLE_EMTE), .ENABLE_APRR(ENABLE_APRR),
        .ENABLE_SPRR(ENABLE_SPRR), .ENABLE_GXF(ENABLE_GXF), .ENABLE_ZICNTR(ENABLE_ZICNTR),
        .ENABLE_IRQ(ENABLE_IRQ), .ENABLE_A(ENABLE_A), .ENABLE_C(ENABLE_C),
        .ENABLE_B(ENABLE_ZBA && ENABLE_ZBB && ENABLE_ZBS), .ENABLE_ZKR(ENABLE_ZKR),
        .ENABLE_SDTRIG(ENABLE_SDTRIG), .ENABLE_ZFINX(ENABLE_ZFINX)
    ) csr (
        .clk(clk),
        .reset(reset),
        .stall(stall),
        .pc_current(pc),
        .pc_plus4(pc_plus4),
        .trap_cause(trap_cause_rec),
        .exc_valid(exc_valid),
        .trap_val(trap_val),
        .is_mret(is_mret),
        .is_genter(is_genter),
        .is_gexit(is_gexit),
        .is_gret(is_gret),
        .trap_taken(trap_taken),
        .trap_pc(trap_pc),
        .exc_pc(exc_pc),
        .ret_taken(ret_taken),
        .ret_pc(ret_pc),
        .csr_req(is_csr & csr_writes & ~stall),
        .csr_addr(insn[31:20]),
        .csr_wdata(csr_wdata),
        .csr_op(insn[14:12]),
        .csr_rdata(csr_rdata),
        .priv_mode(priv_mode),
        .data_priv(data_priv),
        .mcounteren_out(mcounteren),
        .es_opst(es_opst), .es_entropy(es_entropy), .es_take(es_take),
        .mseccfg_useed_out(mseccfg_useed),
        .tr_exec(tr_exec), .tr_load(tr_load), .tr_store(tr_store), .tr_m(tr_m), .tr_u(tr_u),
        .tr_napot(tr_napot), .tr_tdata2(tr_tdata2), .tr_mte(tr_mte),
        .frm_out(frm), .fp_done(is_fp & fpu_valid), .fp_flags(fpu_flags),
        .irq_msip(irq_msip), .irq_mtip(irq_mtip), .irq_meip(irq_meip), .mtime(mtime),
        .is_wfi(is_wfi), .irq_take(irq_take), .irq_cause(irq_cause), .wfi_wake(wfi_wake),
        .pmpcfg_out(pmpcfg),
        .pmpaddr_out(pmpaddr),
        .pac_ia_key_out(pac_ia_key),
        .pac_da_key_out(pac_da_key),
        .ktrr_base_out(ktrr_base),
        .ktrr_limit_out(ktrr_limit),
        .ktrr_locked_out(ktrr_locked),
        .aprr_mask_out(aprr_mask),
        .sprr_out(sprr),
        .gxf_g_out(gxf_g),
        .gxf_gt_out(gxf_gt),
        .gxf_protect_out(gxf_protect),
        .mte_ctrl_out(mte_ctrl),
        .mte_seed_new(mte_seed_new),
        .mte_seed_we(mte_seed_we),
        .tag_async_set(tag_async_set),
        .tag_is_store(tag_is_store),
        .tag_fault_addr(data_addr_eff)
    );

    // Gate register writes during traps and stalls
    logic reg_write_gated;
    assign reg_write_gated = (reg_write & ~ret_taken & ~stall) & ~exc_valid;   // late term last (C11)

    // The fused FP opcodes are 100xx11; without Zfinx they are illegal and the port stays rd's.
    logic [4:0] rs3;
    assign rs3 = (ENABLE_ZFINX && insn[6:4] == 3'b100) ? insn[31:27] : insn[11:7];

    reg_file register_file_inst (
        .clk(clk),
        .rs1(insn[19:15]),
        .rs2(insn[24:20]),
        .rd(insn[11:7]),
        .wd3(result),
        .we3(reg_write_gated),
        .rd1(rd1),
        .rd2(rd2),
        .rd_addr2(rs3),             // 3rd port: reg[rd] for AUT, rs3 for the fused FP ops
        .rd3(rd3)
    );

    qarma64 pac_engine (
        .clk(clk),
        .reset(reset),
        .start(qarma_start),
        .plaintext({32'b0, rd1}),
        .tweak({32'b0, rd2}),
        .key(pac_key_selected),
        .result(qarma_result),
        .valid(qarma_valid),
        .busy(qarma_busy)
    );

    muldiv_unit muldiv_engine (
        .clk(clk),
        .reset(reset),
        .start(muldiv_start),
        .kill(f_front),
        .op(insn[14:12]),
        .a(rd1),
        .b(rd2),
        .result(muldiv_result),
        .valid(muldiv_valid),
        .busy(muldiv_busy)
    );

    // Single-precision FP on the integer registers (result_src 1100). The rounding mode is the
    // instruction's, or frm when it says dynamic (7); the controller has checked it.
    if (ENABLE_ZFINX) begin : g_fpu
        fpu_unit fpu (
            .clk(clk),
            .reset(reset),
            .start(is_fp & ~fpu_busy),
            .sel(insn[6:5] == 2'b10),   // the FP major opcodes: early, for operand isolation
            .kill(f_front),
            .op(fp_op),
            .rm((insn[14:12] == 3'd7) ? frm : insn[14:12]),
            .a(rd1),
            .b(rd2),
            .c(rd3),
            .result(fpu_result),
            .flags(fpu_flags),
            .valid(fpu_valid),
            .busy(fpu_busy)
        );
    end else begin : g_no_fpu
        assign fpu_result = 32'b0;
        assign fpu_flags  = 5'b0;
        assign fpu_valid  = 1'b0;
        assign fpu_busy   = 1'b0;
    end

    assign src_b = alu_src ? imm_ext : rd2;
    alu core_alu (
        .src_a(rd1),
        .src_b(src_b),
        .alu_ctrl(alu_ctrl),
        .alu_result(alu_result)
    );

    assign mem_addr = data_addr_eff;

    // Zba/Zbb/Zbs (result_src 1011). Not built when none of them is.
    logic [31:0] bitmanip_result;
    if (ENABLE_ZBA || ENABLE_ZBB || ENABLE_ZBS) begin : g_bitmanip
        bitmanip_unit bitmanip (.a(rd1), .b(src_b), .instr(insn), .result(bitmanip_result));
    end else begin : g_no_bitmanip
        assign bitmanip_result = 32'b0;
    end

    // Sub-word load alignment
    always_comb begin
        logic [1:0] addr_lo = mem_addr[1:0];
        logic [7:0] bytev;
        logic [15:0] halfv;
        case(addr_lo)
            2'b00: bytev = mem_rdata[7:0];
            2'b01: bytev = mem_rdata[15:8];
            2'b10: bytev = mem_rdata[23:16];
            2'b11: bytev = mem_rdata[31:24];
        endcase
        case(addr_lo[1])
            1'b0: halfv = mem_rdata[15:0];
            1'b1: halfv = mem_rdata[31:16];
        endcase
        case(insn[14:12])
            3'b000: load_val = {{24{bytev[7]}}, bytev}; // lb
            3'b001: load_val = {{16{halfv[15]}}, halfv}; // lh
            3'b010: load_val = mem_rdata;               // lw
            3'b100: load_val = {24'b0, bytev};          // lbu
            3'b101: load_val = {16'b0, halfv};          // lhu
            default: load_val = 32'b0;
        endcase
    end

    // A extension. The AMO's new value from the old word (mem_rdata, combinational) and rs2:
    // one cycle, the read and the write of the same word. funct5 = insn[31:27].
    logic [31:0] amo_result;
    always_comb begin
        case (insn[31:27])
            5'b00001: amo_result = rd2;                                              // swap
            5'b00000: amo_result = mem_rdata + rd2;                                  // add
            5'b00100: amo_result = mem_rdata ^ rd2;                                  // xor
            5'b01100: amo_result = mem_rdata & rd2;                                  // and
            5'b01000: amo_result = mem_rdata | rd2;                                  // or
            5'b10000: amo_result = ($signed(mem_rdata) < $signed(rd2)) ? mem_rdata : rd2; // min
            5'b10100: amo_result = ($signed(mem_rdata) < $signed(rd2)) ? rd2 : mem_rdata; // max
            5'b11000: amo_result = (mem_rdata < rd2) ? mem_rdata : rd2;              // minu
            default:  amo_result = (mem_rdata < rd2) ? rd2 : mem_rdata;              // maxu
        endcase
    end
    // The LR/SC reservation: one word. LR sets it when it commits; every SC clears it; so does
    // every trap, interrupt and instruction redirect of the privilege/G machinery (mret,
    // genter, gexit, gret: trap_taken), so a reservation never crosses a privilege or
    // G-mode change. An SC succeeds iff it holds the reservation for its word; its faults
    // don't depend on that (it is checked as a store either way).
    logic        resv_valid, sc_ok;
    logic [29:0] resv_addr;
    assign sc_ok = ENABLE_A & resv_valid & (resv_addr == data_addr_eff[31:2]);
    always_ff @(posedge clk) begin
        if (reset || !ENABLE_A) begin
            resv_valid <= 1'b0;
            resv_addr  <= 30'b0;
        end else if (trap_taken || (is_sc && !stall)) begin
            resv_valid <= 1'b0;
        end else if (is_lr && !stall) begin
            resv_valid <= 1'b1;
            resv_addr  <= data_addr_eff[31:2];
        end
    end

    // Sub-word store alignment + byte enables. The commit gate (no trap, no stall) is applied
    // last, with the late exc_valid as the final AND (perf C11); same function as gating the
    // whole block on is_store && !trap_taken && !stall.
    logic [3:0]  be_raw;
    logic [31:0] sd_raw;
    logic        store_commit;
    always_comb begin
        be_raw = 4'b0000;
        sd_raw = 32'b0;
        if(is_store) begin
            case(insn[14:12])
                3'b000: begin // sb
                    case(mem_addr[1:0])
                        2'b00: begin be_raw = 4'b0001; sd_raw[7:0]   = rd2[7:0]; end
                        2'b01: begin be_raw = 4'b0010; sd_raw[15:8]  = rd2[7:0]; end
                        2'b10: begin be_raw = 4'b0100; sd_raw[23:16] = rd2[7:0]; end
                        2'b11: begin be_raw = 4'b1000; sd_raw[31:24] = rd2[7:0]; end
                    endcase
                end
                3'b001: begin // sh
                    case(mem_addr[1:0])
                        2'b00: begin be_raw = 4'b0011; sd_raw[15:0]  = rd2[15:0]; end
                        2'b10: begin be_raw = 4'b1100; sd_raw[31:16] = rd2[15:0]; end
                        default: ;
                    endcase
                end
                3'b010: begin // sw, and SC.W / AMO*.W (A)
                    be_raw = (is_sc & ~sc_ok) ? 4'b0000 : 4'b1111;   // a failed SC writes nothing
                    sd_raw = is_amo ? amo_result : rd2;
                end
                default: ;
            endcase
        end
    end

    assign store_commit = (~ret_taken & ~stall) & ~exc_valid;   // == ~trap_taken & ~stall
    assign mem_be       = be_raw & {4{store_commit}};
    assign mem_re       = (is_load | is_amo) & store_commit;     // same commit gate as stores
    assign store_data   = sd_raw & {32{store_commit}};

    assign mem_wdata = store_data;

    // Branch resolution: a dedicated comparator straight off the register file (perf C6), so
    // the branch decision -> pc_next no longer waits for the ALU's op decode, src_b mux and
    // result mux plus a 32-bit zero detect. Same outcome as the old SUB/SLT/SLTU + zero flag.
    logic br_eq, br_lt, br_ltu;
    assign br_eq  = (rd1 == rd2);
    assign br_lt  = ($signed(rd1) < $signed(rd2));
    assign br_ltu = (rd1 < rd2);
    always_comb begin
        case(insn[14:12])
            3'b000: taken = branch &  br_eq;   // beq
            3'b001: taken = branch & ~br_eq;   // bne
            3'b100: taken = branch &  br_lt;   // blt
            3'b101: taken = branch & ~br_lt;   // bge
            3'b110: taken = branch &  br_ltu;  // bltu
            3'b111: taken = branch & ~br_ltu;  // bgeu
            default: taken = 0;
        endcase
    end

    // Result mux (result_src widened 3->4b in Phase 0)
    always_comb begin
        case (result_src)
            4'b0000: result = alu_result;
            4'b0001: result = load_val;
            4'b0010: result = pc_plus4;           // JAL/JALR link
            4'b0011: result = pc + imm_ext;       // AUIPC
            4'b0100: result = imm_ext;            // LUI
            4'b0101: result = csr_rdata;
            4'b0110: result = qarma_result[31:0]; // PAC
            4'b0111: result = irg_result;         // MTE IRG
            4'b1000: result = ldg_result;         // MTE LDG
            4'b1001: result = muldiv_result;      // RV32M (iterative)
            4'b1010: result = {31'b0, ~sc_ok};    // SC.W: 0 = stored, 1 = failed
            4'b1011: result = bitmanip_result;    // Zba/Zbb/Zbs
            4'b1100: result = fpu_result;         // Zfinx (multi-cycle)
            default: result = 32'b0;
        endcase
    end

    // SVA (Phase V.2): cross-module invariants riscv_cpu can see both sides of.
    // MTE strip invariants (restated with the upper-half strip, user-approved): with MTE on
    // and an upper-half base no tag nibble reaches PMP/KTRR/mem_addr; otherwise the address
    // passes unchanged; and whatever the base, no tagged address ever reaches DMEM.
    assert property (@(posedge clk) disable iff (reset)
        mte_strip |-> (data_addr_eff[27:24] == 4'h0));
    assert property (@(posedge clk) disable iff (reset)
        !mte_strip |-> (data_addr_eff == agu_addr));
    assert property (@(posedge clk) disable iff (reset)
        (mte_en && data_addr_eff[31:28] == 4'h8) |-> (data_addr_eff[27:24] == 4'h0));
    // Zkr: entropy is consumed only by a seed access that retires (no trap, not stalled), in ES16.
    assert property (@(posedge clk) disable iff (reset)
        es_take |-> (ENABLE_ZKR && is_csr && insn[31:20] == 12'h015 && !exc_valid && !stall
                     && es_opst == 2'b10));
    // A fetch-faulted instruction never stalls and starts no unit, and nothing traps while
    // stalled (interrupts wait for ~stall, an AUT failure fires on qarma_valid): the trap
    // entry gate on ~stall (B1) is now defence in depth.
    assert property (@(posedge clk) disable iff (reset)
        f_front |-> (!stall && !qarma_start));
    assert property (@(posedge clk) disable iff (reset)
        (f_front && !muldiv_busy) |=> !muldiv_busy);
    assert property (@(posedge clk) disable iff (reset)
        (f_front && !fpu_busy) |=> !fpu_busy);
    // Sdtrig: no trigger fires while G = 1 or without the feature, and a fired one reports
    // pc (execute) or the access address (load/store) as mtval.
    assert property (@(posedge clk) disable iff (reset)
        (f_bpx | f_bpd) |-> (ENABLE_SDTRIG && !gxf_g));
    assert property (@(posedge clk) disable iff (reset)
        f_bpx |-> (trap_val == pc));
    assert property (@(posedge clk) disable iff (reset)
        (~hi4 & f_bpd) |-> (trap_val == data_addr_eff));
    assert property (@(posedge clk) disable iff (reset)
        stall |-> !exc_valid);
    // C5: the dedicated address adder equals the ALU's address add on every memory op.
    assert property (@(posedge clk) disable iff (reset)
        is_memop |-> (agu_addr == alu_result));
    // genter's redirect actually lands.
    assert property (@(posedge clk) disable iff (reset)
        is_genter |=> (pc == $past(trap_pc)));
    // Once PROTECT is set, a non-guarded CSR touch on the guarded-only set is always illegal.
    assert property (@(posedge clk) disable iff (reset)
        (is_csr & gxf_protect & ~gxf_g & is_guarded_csr(insn[31:20], PMP_ENTRIES, ENABLE_APRR)) |-> (trap_cause_merged != 5'd0));
    // B2: each tier, when it is the highest asserted fault (~hi_{k-1}), yields exactly its
    // cause; with the completeness pair below this pins the merge to the top fault in every
    // combination, catching a reorder the per-primitive tests never exercise together.
    assert property (@(posedge clk) disable iff (reset)
        f_bpx |-> (exc_valid && trap_cause_merged == CAUSE_EBREAK));
    assert property (@(posedge clk) disable iff (reset)
        (~f_bpx & f_ifetch) |-> (exc_valid && trap_cause_merged == CAUSE_IFETCH));
    assert property (@(posedge clk) disable iff (reset)
        (~hi1 & f_imis) |-> (exc_valid && trap_cause_merged == CAUSE_INSTR_MISALIGN));
    assert property (@(posedge clk) disable iff (reset)
        (~hi2 & f_ctrl) |-> (exc_valid &&
            trap_cause_merged == ((|trap_cause) ? {1'b0, trap_cause} : CAUSE_ILLEGAL)));
    assert property (@(posedge clk) disable iff (reset)
        (~hi3 & f_pac) |-> (exc_valid && trap_cause_merged == CAUSE_PAC));
    assert property (@(posedge clk) disable iff (reset)
        (~hi4 & f_bpd) |-> (exc_valid && trap_cause_merged == CAUSE_EBREAK));
    assert property (@(posedge clk) disable iff (reset)
        (~hi4b & f_lmis) |-> (exc_valid && trap_cause_merged == CAUSE_LOAD_MISALIGN));
    assert property (@(posedge clk) disable iff (reset)
        (~hi5 & f_smis) |-> (exc_valid && trap_cause_merged == CAUSE_STORE_MISALIGN));
    assert property (@(posedge clk) disable iff (reset)
        (~hi6 & f_ktrr) |-> (exc_valid && trap_cause_merged == CAUSE_KTRR));
    // The PMP 26-vs-5/7 choice is checked against perm_overlay, the selected-entry derivation,
    // on purpose: the logic uses pmp_unit's per-entry load_overlay/store_overlay (perf C13), so
    // these two asserts compare two independent derivations.
    assert property (@(posedge clk) disable iff (reset)
        (~hi7 & f_pload) |-> (exc_valid &&
            trap_cause_merged == (perm_overlay ? CAUSE_PERM : CAUSE_LOAD)));
    assert property (@(posedge clk) disable iff (reset)
        (~hi8 & f_pstore) |-> (exc_valid &&
            trap_cause_merged == (perm_overlay ? CAUSE_PERM : CAUSE_STORE)));
    assert property (@(posedge clk) disable iff (reset)
        (~hi9 & f_mte) |-> (exc_valid && trap_cause_merged == CAUSE_MTE));
    // Completeness: exc_valid fires iff an interrupt is taken or some tier is asserted, and no
    // fault => cause 0.
    assert property (@(posedge clk) disable iff (reset)
        exc_valid == (irq_take | hi9 | f_mte));
    // The recorded cause is the interrupt's when one is taken, else the synchronous one.
    assert property (@(posedge clk) disable iff (reset)
        trap_cause_rec == (irq_take ? irq_cause : trap_cause_merged));
    // Interrupts: never in guarded mode, never mid-stall, never on WFI itself.
    assert property (@(posedge clk) disable iff (reset)
        irq_take |-> (~gxf_g & ~stall & ~is_wfi));
    assert property (@(posedge clk) disable iff (reset)
        ~exc_valid |-> (trap_cause_merged == 5'd0));
    // A2: a STG whose granule is not write-permitted must trap (so the recolor is suppressed).
    assert property (@(posedge clk) disable iff (reset)
        (stg_wr & pmp_store_fault) |-> trap_taken);
    // A1: once PROTECT commits the guarded TCB, no store may modify code memory (IMEM), so
    // the guarded stub genter lands on cannot be rewritten by the (untrusted) kernel.
    assert property (@(posedge clk) disable iff (reset)
        (gxf_protect & is_store & (data_addr_eff[31:16] == 16'h0000)) |-> ktrr_fault);
endmodule
