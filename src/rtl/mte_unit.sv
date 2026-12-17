// mte_unit — Memory Tagging (Apple MTE analog, devdocs/phases/phase-1-mte.md).
// Tags each 16 B DMEM granule with a 4-bit color in a dedicated tag RAM (not carved from
// DMEM). A load/store whose pointer tag (top nibble of bits [27:24], stripped by
// riscv_cpu's data_addr_eff) disagrees with its granule's stored tag is a mismatch; tag
// 0 is the untagged/wildcard value and never mismatches; tag 0xF is poison and always
// mismatches (EMTE canonical validation). Async mode (mte_ctrl.SYNC=0) latches a sticky
// status bit for software to poll; sync mode (EMTE) raises a precise trap instead.
module mte_unit #(
    // v2 config: without EMTE there is no poison tag and no STRICT; SYNC is tied off upstream
    // (mte_ctrl is WARL), so a mismatch only ever sets the async status.
    parameter bit ENABLE_EMTE = 1'b1
) (
    input  logic clk,
    input  logic reset,

    input  logic en,       // mte_ctrl.EN
    input  logic sync,     // mte_ctrl.SYNC: 0=async (MTE), 1=sync precise trap (EMTE)
    input  logic strict,   // mte_ctrl.STRICT: untagged ptr -> colored granule also faults (EMTE)
    input  logic stg_en,   // mte_ctrl.STG_EN

    input  logic [31:0] seed,      // the value being written to mte_seed (valid with seed_we)
    input  logic         seed_we,   // pulses when software writes mte_seed

    input  logic [31:0] data_addr_eff,  // stripped effective data address
    input  logic [3:0]  ptr_tag,        // pointer's tag nibble, alu_result[27:24]

    input  logic is_load,
    input  logic is_store,
    input  logic is_stg,
    input  logic is_ldg,
    input  logic is_irg,
    input  logic stall,
    input  logic trap_taken,

    output logic tag_sync_fault,   // Phase 2: synchronous trap trigger
    output logic tag_async_set,    // Phase 1: sets mte_status sticky bit
    output logic [3:0] mem_tag,    // granule's stored tag, for LDG writeback
    output logic [3:0] rand_tag    // IRG's freshly generated tag, for writeback
);

    localparam int GRANULES = 4096;   // 64 KiB DMEM / 16 B granule
    localparam logic [15:0] DMEM_HI = 16'h8000;  // DMEM base high half (fixed memory map)

    logic [3:0] tag_ram [GRANULES];
    logic [11:0] granule_idx;
    assign granule_idx = data_addr_eff[15:4];
    assign mem_tag = tag_ram[granule_idx];

    // Only DMEM is tagged (F4): the tag RAM is indexed by the low 16 bits, so without this
    // gate IMEM/MMIO accesses would alias onto DMEM granules and a poison could fault them.
    logic in_dmem;
    assign in_dmem = (data_addr_eff[31:16] == DMEM_HI);

    // Canonical validation (EMTE): tag 0xF is poison, faults on any color (a "strong"
    // free). STRICT additionally faults an untagged (tag-0) pointer on a colored granule.
    logic match_fail;
    assign match_fail = en & in_dmem & (is_load | is_store) & (
                             (ENABLE_EMTE & mem_tag == 4'hF)
                           | (ptr_tag != mem_tag & ptr_tag != 4'h0)
                           | (ENABLE_EMTE & strict & ptr_tag == 4'h0 & mem_tag != 4'h0) );

    assign tag_sync_fault = match_fail &  sync;  // EMTE: precise trap on the faulting instruction
    assign tag_async_set  = match_fail & ~sync;  // MTE: sticky status bit only

    // STG: writes the granule's tag. Gated by STG_EN so MTE can be enabled read-only.
    // Power-on the tag RAM to 0 (untagged) so its state is defined, not X (audit B5). A real
    // SRAM macro isn't reset either; this is the sim-level equivalent, and MTE is off at reset
    // regardless, so no granule's tag is ever read before software colors it.
    initial begin
        for (int i = 0; i < GRANULES; i++) tag_ram[i] = 4'h0;
    end
    always_ff @(posedge clk) begin
        if (is_stg & stg_en & in_dmem & ~stall & ~trap_taken)
            tag_ram[granule_idx] <= ptr_tag;
    end

    // 32-bit maximal-length LFSR (taps 32,22,2,1), seeded from mte_seed for a
    // reproducible-in-sim IRG. Advances one step per retired IRG: one that traps (or whose
    // fetch was denied, or that an interrupt preempts) leaves it alone.
    logic [31:0] lfsr;
    logic        lfsr_feedback;
    assign lfsr_feedback = lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0];

    always_ff @(posedge clk) begin
        if (reset)
            lfsr <= 32'd1; // matches mte_seed's reset value so IRG is deterministic before any reseed
        else if (seed_we)
            lfsr <= (seed == 32'b0) ? 32'hFFFF_FFFF : seed;  // 0 would lock up this LFSR
        else if (is_irg & ~stall & ~trap_taken)
            lfsr <= {lfsr[30:0], lfsr_feedback};
    end

    // Tag 0 (wildcard) and 0xF (poison, Phase 2) are reserved -- IRG only ever colors
    // with 1-14 so a freshly-allocated granule can never collide with either meaning.
    always_comb begin
        case (lfsr[3:0])
            4'h0:    rand_tag = 4'h1;
            4'hF:    rand_tag = 4'hE;
            default: rand_tag = lfsr[3:0];
        endcase
    end

    // SVA (Phase V.2): a committed STG write is actually readable back the next cycle.
    property stg_write_lands;
        @(posedge clk) disable iff (reset)
        (is_stg & stg_en & ~stall & ~trap_taken)
            |=> (tag_ram[$past(granule_idx)] == $past(ptr_tag));
    endproperty
    assert property (stg_write_lands);

    // sync/async are mutually exclusive outcomes of the same mismatch, never both.
    assert property (@(posedge clk) disable iff (reset) ~(tag_sync_fault & tag_async_set));
    // async mode (sync=0) never raises the synchronous fault.
    assert property (@(posedge clk) disable iff (reset) ~sync |-> ~tag_sync_fault);
    // IRG never generates the reserved wildcard/poison tags.
    assert property (@(posedge clk) disable iff (reset) rand_tag != 4'h0 && rand_tag != 4'hF);

endmodule
