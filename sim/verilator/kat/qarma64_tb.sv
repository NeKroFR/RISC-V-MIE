// QARMA-64-5 known-answer test. Two vectors, both for this core's exact configuration
// (r=5, S-Box sigma_0, M = Q = M4,2 -- see qarma64.sv):
//   v1: Avanzi 2016 (docs/2016-444.pdf) Appendix A.1, QARMA64_5-sigma0 -- the external
//       correctness anchor (published ciphertext).
//   v2: a second input set. Its expected ciphertext was produced by an independent
//       Python model of the algorithm that was first validated to reproduce v1's published
//       result, then cross-checked against this RTL (two independent implementations
//       agreeing). It widens data-path coverage beyond v1's single input (audit A5/F6).
// Standalone top-level, driven directly via the --binary flag; no C++ harness needed.
module qarma64_tb;
    logic clk = 0;
    always #5 clk = ~clk;

    logic reset, start;
    logic [63:0] plaintext, tweak, result;
    logic [127:0] key;
    logic valid, busy;

    qarma64 dut (
        .clk(clk), .reset(reset), .start(start),
        .plaintext(plaintext), .tweak(tweak), .key(key),
        .result(result), .valid(valid), .busy(busy)
    );

    // {P, T, w0, k0, expected C}. This core's key port is {w0, k0} (see qarma64.sv header).
    localparam logic [63:0] P1=64'hfb623599da6e8127, T1=64'h477d469dec0b8762,
                            W1=64'h84be85ce9804e94b, K1=64'hec2802d4e0a488e9,
                            E1=64'h3ee99a6c82af0c38;   // paper Appendix A.1
    localparam logic [63:0] P2=64'h0123456789abcdef, T2=64'hfedcba9876543210,
                            W2=64'h0f1e2d3c4b5a6978, K2=64'h8796a5b4c3d2e1f0,
                            E2=64'hdf3817e1ace6fb25;   // independent model, cross-checked

    // Drives one encryption and checks the result; $fatal on mismatch/timeout.
    task automatic run_vec(input [63:0] p, t, w, k, e, input int id);
        plaintext = p; tweak = t; key = {w, k};
        @(posedge clk); start = 1;
        @(posedge clk); start = 0;
        for (int i = 0; i < 50; i++) begin
            @(posedge clk); #1;
            if (valid) begin
                #1;
                if (result === e)
                    $display("[PASS] QARMA-64-5 KAT v%0d: result=%h", id, result);
                else begin
                    $display("[FAIL] QARMA-64-5 KAT v%0d: got=%h expected=%h", id, result, e);
                    $fatal(1);
                end
                @(posedge clk);   // let `running` drop before the next start
                return;
            end
        end
        $display("[FAIL] QARMA-64-5 KAT v%0d: timed out waiting for valid", id);
        $fatal(1);
    endtask

    initial begin
        plaintext = 0; tweak = 0; key = 0;
        reset = 1; start = 0;
        repeat (2) @(posedge clk);
        reset = 0;
        run_vec(P1, T1, W1, K1, E1, 1);
        run_vec(P2, T2, W2, K2, E2, 2);
        $display("[PASS] QARMA-64-5 KAT: both vectors match");
        $finish;
    end
endmodule
