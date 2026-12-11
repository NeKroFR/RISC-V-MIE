// clint: the machine timer and software interrupt block (SiFive CLINT layout, one hart).
// A SoC peripheral, outside the core: Top maps it at 0x0200_0000 and wires msip/mtip to the
// core's irq pins and mtime to its time CSR.
//
//   +0x0000  msip       b0 = software interrupt pending (other bits read 0)
//   +0x4000  mtimecmp   low word    +0x4004 high word   (reset all ones: no timer interrupt)
//   +0xBFF8  mtime      low word    +0xBFFC high word   (counts every clock; writable)
//
// Byte enables are honoured. A write to mtime replaces that cycle's increment. mtip is a
// register (mtime >= mtimecmp as of the previous clock), so every output is a flop.
module clint (
    input  logic        clk,
    input  logic        reset,
    input  logic        sel,        // the access is to this block (address decoded by the SoC)
    input  logic [15:0] addr,       // offset within the block
    input  logic [31:0] wdata,
    input  logic [3:0]  be,         // store byte enables (0 = no store)
    output logic [31:0] rdata,
    output logic        msip,
    output logic        mtip,
    output logic [63:0] mtime
);
    logic [63:0] mtimecmp;

    function automatic logic [31:0] merge(input logic [31:0] old, input logic [31:0] nw,
                                          input logic [3:0] en);
        for (int i = 0; i < 4; i++) merge[8*i +: 8] = en[i] ? nw[8*i +: 8] : old[8*i +: 8];
    endfunction

    logic wr;
    assign wr = sel & (|be);

    always_ff @(posedge clk) begin
        if (reset) begin
            msip     <= 1'b0;
            mtimecmp <= '1;
            mtime    <= 64'b0;
            mtip     <= 1'b0;
        end else begin
            mtip <= (mtime >= mtimecmp);
            if (wr && addr == 16'h0000 && be[0]) msip <= wdata[0];
            if (wr && addr == 16'h4000) mtimecmp[31:0]  <= merge(mtimecmp[31:0],  wdata, be);
            if (wr && addr == 16'h4004) mtimecmp[63:32] <= merge(mtimecmp[63:32], wdata, be);
            if (wr && addr == 16'hBFF8)      mtime <= {mtime[63:32], merge(mtime[31:0], wdata, be)};
            else if (wr && addr == 16'hBFFC) mtime <= {merge(mtime[63:32], wdata, be), mtime[31:0]};
            else                             mtime <= mtime + 64'd1;
        end
    end

    always_comb begin
        case (addr)
            16'h0000: rdata = {31'b0, msip};
            16'h4000: rdata = mtimecmp[31:0];
            16'h4004: rdata = mtimecmp[63:32];
            16'hBFF8: rdata = mtime[31:0];
            16'hBFFC: rdata = mtime[63:32];
            default:  rdata = 32'b0;
        endcase
    end
endmodule
