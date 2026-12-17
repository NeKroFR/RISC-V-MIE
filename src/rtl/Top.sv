module Top #(
    parameter int IMEM_SIZE = 16384, // 64KB
    parameter int DMEM_SIZE = 16384, // 64KB
    // Core configuration (see riscv_cpu and devdocs/phases/phase-v2-1-config.md).
    parameter bit ENABLE_M    = 1'b1,
    parameter bit ENABLE_PAC  = 1'b1,
    parameter bit ENABLE_KTRR = 1'b1,
    parameter int PMP_ENTRIES = 4,
    parameter bit ENABLE_MTE  = 1'b1,
    parameter bit ENABLE_EMTE = 1'b1,
    parameter bit ENABLE_APRR = 1'b1,
    parameter bit ENABLE_SPRR = 1'b1,
    parameter bit ENABLE_GXF  = 1'b1,
    parameter bit ENABLE_ZIFENCEI = 1'b1,
    parameter bit ENABLE_ZICNTR   = 1'b1,
    parameter bit ENABLE_IRQ      = 1'b1,
    parameter bit ENABLE_A        = 1'b1,
    parameter bit ENABLE_ZBA      = 1'b1,
    parameter bit ENABLE_ZBB      = 1'b1,
    parameter bit ENABLE_ZBS      = 1'b1,
    parameter bit ENABLE_C        = 1'b1,
    parameter bit ENABLE_ZKR      = 1'b1,
    parameter bit ENABLE_SDTRIG   = 1'b1,
    parameter bit ENABLE_ZFINX    = 1'b1
) (
    input logic clk,
    input logic reset,
    input logic verbosity
);

    import "DPI-C" function int dpi_getchar();

    localparam logic [31:0] UART_ADDR = 32'h4000_0000;
    localparam logic [31:0] UART_LSR  = 32'h4000_0004;
    localparam logic [31:0] EXIT_ADDR = 32'h1000_0000;
    // CLINT (machine timer + software interrupt) at 0x0200_0000, with ENABLE_IRQ.

    logic        clint_sel, irq_msip, irq_mtip, irq_meip;
    logic [31:0] clint_rdata;
    logic [63:0] mtime;
    logic        es_take;      // entropy source: the core consumed its 16 bits (Zkr seed)
    logic [1:0]  es_opst;
    logic [15:0] es_entropy;

    logic [31:0] pc, instr, instr_next, mem_addr, mem_wdata, mem_rdata;
    logic [3:0]  mem_be;
    logic        mem_re;

    // UART Internal State
    logic [7:0] rx_buffer;
    logic       rx_ready;

    // .text (IMEM)
    logic [31:0] imem [0:IMEM_SIZE-1];
    initial $readmemh("imem.hex", imem);
    assign instr      = imem[pc[15:2]];
    assign instr_next = imem[pc[15:2] + 14'd1];   // wraps; the core faults a fetch past IMEM

    // .data (DMEM)
    logic [31:0] dmem [0:DMEM_SIZE-1];
    initial $readmemh("dmem.hex", dmem);

    // MEMORY READ
    always_comb begin
        mem_rdata = 32'b0;
        if (mem_addr[31:16] == 16'h8000) begin
            mem_rdata = dmem[mem_addr[15:2]];
        end
        else if (mem_addr[31:16] == 16'h0000) begin
            mem_rdata = imem[mem_addr[15:2]];
        end
        else if (clint_sel) begin
            mem_rdata = clint_rdata;
        end
        else if (mem_addr == UART_ADDR) begin
            mem_rdata = {24'b0, rx_buffer};
        end
        else if (mem_addr == UART_LSR) begin
            // Bit 5: TX Ready (always 1)
            // Bit 0: RX Ready
            mem_rdata = {26'b0, 1'b1, 4'b0, rx_ready};
        end
    end

    // MEMORY WRITE (UART & DMEM)
    always_ff @(posedge clk) begin
        if (reset) begin
            rx_ready <= 1'b0;
            rx_buffer <= 8'd0;
        end else begin
            // Poll for input if buffer is empty
            if (!rx_ready) begin
                int c = dpi_getchar();
                if (c != -1) begin
                    rx_buffer <= c[7:0];
                    rx_ready  <= 1'b1;
                end
            end

            // Handle CPU Actions
            if (|mem_be) begin
                if (mem_addr == UART_ADDR) begin
                    // Write to UART
                    if (mem_be[0]) begin 
                        $write("%c", mem_wdata[7:0]); 
                        $fflush(); 
                    end
                end else if (mem_addr == EXIT_ADDR) begin
                    $display("\n[EXIT] Program terminated at with return value %0d.", mem_wdata);
                    $finish;
                end else if (mem_addr[31:16] == 16'h8000) begin
                    // Write to DMEM
                    if (mem_be[0]) dmem[mem_addr[15:2]][7:0]   <= mem_wdata[7:0];
                    if (mem_be[1]) dmem[mem_addr[15:2]][15:8]  <= mem_wdata[15:8];
                    if (mem_be[2]) dmem[mem_addr[15:2]][23:16] <= mem_wdata[23:16];
                    if (mem_be[3]) dmem[mem_addr[15:2]][31:24] <= mem_wdata[31:24];
                end else if (mem_addr[31:16] == 16'h0000) begin
                    // Write to IMEM
                    if (mem_be[0]) imem[mem_addr[15:2]][7:0]   <= mem_wdata[7:0];
                    if (mem_be[1]) imem[mem_addr[15:2]][15:8]  <= mem_wdata[15:8];
                    if (mem_be[2]) imem[mem_addr[15:2]][23:16] <= mem_wdata[23:16];
                    if (mem_be[3]) imem[mem_addr[15:2]][31:24] <= mem_wdata[31:24];
                end
            end

            // Clear RX flag when a load of the data register COMMITS. mem_re is the core's
            // load-commit strobe: a load the core refuses (PMP/KTRR/MTE fault, misaligned, ...)
            // must not consume the byte. (Before: any load opcode at UART_ADDR cleared it.)
            // Only a byte that is actually pending is consumed: when rx_ready=0 the poll above
            // may be latching a new byte this very cycle, and a read of the (stale) data register
            // must not clear the flag on top of it (that byte would be lost).
            if (mem_re && mem_addr == UART_ADDR && rx_ready) begin
                rx_ready <= 1'b0;
            end
        end
    end

    if (ENABLE_IRQ) begin : g_clint
        assign clint_sel = (mem_addr[31:16] == 16'h0200);
        clint clint_i (
            .clk(clk), .reset(reset), .sel(clint_sel), .addr(mem_addr[15:0]),
            .wdata(mem_wdata), .be(mem_be), .rdata(clint_rdata),
            .msip(irq_msip), .mtip(irq_mtip), .mtime(mtime)
        );
        assign irq_meip = rx_ready;   // external interrupt: the UART has a byte
    end else begin : g_no_clint
        assign clint_sel   = 1'b0;
        assign clint_rdata = 32'b0;
        assign irq_msip    = 1'b0;
        assign irq_mtip    = 1'b0;
        assign irq_meip    = 1'b0;
        assign mtime       = 64'b0;
    end

    // Entropy source behind the Zkr seed CSR: a simulation model (entropy_src.sv), with ENABLE_ZKR.
    if (ENABLE_ZKR) begin : g_es
        entropy_src es_i (.clk(clk), .reset(reset), .take(es_take), .opst(es_opst), .entropy(es_entropy));
    end else begin : g_no_es
        assign es_opst    = 2'b00;
        assign es_entropy = 16'b0;
    end

    // Initialize the CPU
    riscv_cpu #(
        .ENABLE_M(ENABLE_M), .ENABLE_PAC(ENABLE_PAC), .ENABLE_KTRR(ENABLE_KTRR),
        .PMP_ENTRIES(PMP_ENTRIES), .ENABLE_MTE(ENABLE_MTE), .ENABLE_EMTE(ENABLE_EMTE),
        .ENABLE_APRR(ENABLE_APRR), .ENABLE_SPRR(ENABLE_SPRR), .ENABLE_GXF(ENABLE_GXF),
        .ENABLE_ZIFENCEI(ENABLE_ZIFENCEI), .ENABLE_ZICNTR(ENABLE_ZICNTR),
        .ENABLE_IRQ(ENABLE_IRQ), .ENABLE_A(ENABLE_A),
        .ENABLE_ZBA(ENABLE_ZBA), .ENABLE_ZBB(ENABLE_ZBB), .ENABLE_ZBS(ENABLE_ZBS),
        .ENABLE_C(ENABLE_C), .ENABLE_ZKR(ENABLE_ZKR),
        .ENABLE_SDTRIG(ENABLE_SDTRIG), .ENABLE_ZFINX(ENABLE_ZFINX)
    ) cpu (
        .clk(clk),
        .reset(reset),
        .pc(pc),
        .instr(instr),
        .instr_next(instr_next),
        .mem_addr(mem_addr),
        .mem_wdata(mem_wdata),
        .mem_rdata(mem_rdata),
        .mem_be(mem_be),
        .mem_re(mem_re),
        .irq_msip(irq_msip),
        .irq_mtip(irq_mtip),
        .irq_meip(irq_meip),
        .mtime(mtime),
        .es_opst(es_opst),
        .es_entropy(es_entropy),
        .es_take(es_take)
    );
endmodule
