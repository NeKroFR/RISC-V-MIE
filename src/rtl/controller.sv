// Decode. A feature built without (v2 config parameters) has its opcodes decode as illegal.
module controller #(
    parameter bit ENABLE_M   = 1'b1,
    parameter bit ENABLE_PAC = 1'b1,
    parameter bit ENABLE_MTE = 1'b1,
    parameter bit ENABLE_GXF = 1'b1,
    parameter bit ENABLE_IRQ  = 1'b1,
    parameter bit ENABLE_ZIFENCEI = 1'b1,
    parameter bit ENABLE_A    = 1'b1,
    parameter bit ENABLE_ZBA  = 1'b1,
    parameter bit ENABLE_ZBB  = 1'b1,
    parameter bit ENABLE_ZBS  = 1'b1,
    parameter bit ENABLE_ZFINX = 1'b1
) (
    input logic [6:0] opcode,
    input logic [2:0] funct3,
    input logic [6:0] funct7,
    input logic [11:0] funct12,    // instr[31:20]
    input logic       rs1_rd_zero, // instr[19:15] == 0 && instr[11:7] == 0
    output logic reg_write,
    output logic [3:0] result_src,
    output logic is_store,
    output logic alu_src,
    output logic [4:0] alu_ctrl,
    output logic branch,
    output logic jump,
    output logic jalr,
    output logic [3:0] trap_cause, // 0=none, 2=illegal, 3=ebreak, 8/11=ecall
    output logic is_mret,
    output logic is_csr,
    output logic is_pac,
    output logic is_muldiv,   // RV32M op -> iterative muldiv_unit (result_src 1001)
    output logic is_irg,
    output logic is_stg,
    output logic is_ldg,
    output logic is_genter,
    output logic is_gexit,
    output logic is_gret,
    output logic is_wfi,      // M-mode WFI (with interrupts: waits for one to be pending)
    output logic is_lr,       // LR.W  (A): a word load that sets the reservation
    output logic is_sc,       // SC.W  (A): a word store if the reservation holds; rd = 0/1
    output logic is_amo,      // AMO*.W (A): rd = mem[rs1], mem[rs1] = op(mem[rs1], rs2)
    input  logic [2:0] frm,   // fcsr.frm, the dynamic rounding mode (Zfinx)
    output logic is_fp,       // Zfinx op -> multi-cycle fpu_unit (result_src 1100)
    output logic [4:0] fp_op, // fpu_unit's OP_* code
    input  logic [1:0] priv_mode   // 11=M, 00=U
);
    logic [1:0] alu_op;

    // Zba/Zbb/Zbs: the legal encodings, per sub-extension (rs2 = funct12[4:0]). OP and OP-IMM;
    // the result comes from bitmanip_unit (result_src 1011).
    logic [4:0] rs2f;
    logic       b_op, b_imm;
    assign rs2f = funct12[4:0];
    always_comb begin
        b_op = 1'b0;     // OP (0110011)
        case (funct7)
            7'b0010000: b_op = ENABLE_ZBA && (funct3 == 3'b010 || funct3 == 3'b100 || funct3 == 3'b110);
            7'b0100000: b_op = ENABLE_ZBB && (funct3 == 3'b111 || funct3 == 3'b110 || funct3 == 3'b100);
            7'b0000101: b_op = ENABLE_ZBB && funct3[2];                              // min/max(u)
            7'b0000100: b_op = ENABLE_ZBB && funct3 == 3'b100 && rs2f == 5'b0;      // zext.h
            7'b0110000: b_op = ENABLE_ZBB && (funct3 == 3'b001 || funct3 == 3'b101); // rol/ror
            7'b0100100: b_op = ENABLE_ZBS && (funct3 == 3'b001 || funct3 == 3'b101); // bclr/bext
            7'b0110100, 7'b0010100: b_op = ENABLE_ZBS && funct3 == 3'b001;          // binv/bset
            default: ;
        endcase
        b_imm = 1'b0;    // OP-IMM (0010011), funct3 001 / 101
        if (funct3 == 3'b001) case (funct7)
            7'b0110000: b_imm = ENABLE_ZBB && (rs2f == 5'd0 || rs2f == 5'd1 || rs2f == 5'd2
                                               || rs2f == 5'd4 || rs2f == 5'd5); // clz ctz cpop sext.b/h
            7'b0100100, 7'b0110100, 7'b0010100: b_imm = ENABLE_ZBS;                  // bclri binvi bseti
            default: ;
        endcase
        else if (funct3 == 3'b101) case (funct7)
            7'b0110000: b_imm = ENABLE_ZBB;                                          // rori
            7'b0100100: b_imm = ENABLE_ZBS;                                          // bexti
            7'b0010100: b_imm = ENABLE_ZBB && rs2f == 5'b00111;                      // orc.b
            7'b0110100: b_imm = ENABLE_ZBB && rs2f == 5'b11000;                      // rev8
            default: ;
        endcase
    end

    // Zfinx: the legal encodings and fpu_unit's op code. Single precision only (fmt 00). An op
    // that rounds needs a valid rounding mode: static 0..4, or dynamic (7) with frm 0..4.
    logic fp_ok, rm_ok;
    assign rm_ok = (funct3 <= 3'd4) | ((funct3 == 3'd7) & (frm <= 3'd4));
    always_comb begin
        fp_ok = 1'b0;
        fp_op = 5'd0;
        if (!opcode[4]) begin                    // FMADD / FMSUB / FNMSUB / FNMADD (100xx11)
            fp_ok = rm_ok;
            fp_op = 5'd3 + {3'b0, opcode[3:2]};
        end else case (funct7[6:2])              // OP-FP (1010011)
            5'b00000: begin fp_ok = rm_ok; fp_op = 5'd0; end                         // fadd
            5'b00001: begin fp_ok = rm_ok; fp_op = 5'd1; end                         // fsub
            5'b00010: begin fp_ok = rm_ok; fp_op = 5'd2; end                         // fmul
            5'b00011: begin fp_ok = rm_ok; fp_op = 5'd7; end                         // fdiv
            5'b01011: begin fp_ok = rm_ok & (rs2f == 5'd0); fp_op = 5'd8; end        // fsqrt
            5'b00100: begin fp_ok = funct3 <= 3'd2; fp_op = 5'd9 + {3'b0, funct3[1:0]}; end  // fsgnj(n/x)
            5'b00101: begin fp_ok = funct3 <= 3'd1; fp_op = 5'd12 + {4'b0, funct3[0]}; end   // fmin/fmax
            5'b10100: begin fp_ok = funct3 <= 3'd2; fp_op = 5'd16 - {3'b0, funct3[1:0]}; end // fle/flt/feq
            5'b11100: begin fp_ok = (funct3 == 3'd1) & (rs2f == 5'd0); fp_op = 5'd17; end    // fclass
            5'b11000: begin fp_ok = rm_ok & (rs2f[4:1] == 4'd0); fp_op = 5'd18 + {4'b0, rs2f[0]}; end // fcvt.w[u].s
            5'b11010: begin fp_ok = rm_ok & (rs2f[4:1] == 4'd0); fp_op = 5'd20 + {4'b0, rs2f[0]}; end // fcvt.s.w[u]
            default: ;
        endcase
        if (funct7[1:0] != 2'b00) fp_ok = 1'b0;
    end
    // Decoded beside the opcode case below, which only sees it in its default arm: five more arms
    // there would put 3 to 5 levels on every control signal, and so on the critical path.
    assign is_fp = ENABLE_ZFINX & fp_ok
                 & ((opcode == 7'b1010011) | ((opcode[6:4] == 3'b100) & (opcode[1:0] == 2'b11)));

    always_comb begin
        reg_write = 0;
        result_src = 4'b0000;
        is_store = 0;
        alu_src = 0;
        branch = 0;
        jump = 0;
        jalr = 0;
        alu_op = 2'b00;
        trap_cause = 4'd0;
        is_mret = 0;
        is_csr = 0;
        is_pac = 0;
        is_muldiv = 0;
        is_irg = 0;
        is_stg = 0;
        is_ldg = 0;
        is_genter = 0;
        is_gexit = 0;
        is_gret = 0;
        is_wfi = 0;
        is_lr = 0;
        is_sc = 0;
        is_amo = 0;

        case (opcode)
            7'b0000011: begin // load
                reg_write = 1;
                alu_src = 1;
                result_src = 4'b0001;
            end
            7'b0100011: begin // store
                is_store = 1;
                alu_src = 1;
            end
            7'b0110011: begin // R-type
                reg_write = 1;
                alu_op = 2'b10;
                // Legal funct7 set (F10): base 0000000, sub/sra 0100000, M-ext 0000001 (with M).
                if (b_op) result_src = 4'b1011;
                else case (funct3)
                    3'b000, 3'b101:
                        if (!(funct7 == 7'b0000000 || funct7 == 7'b0100000
                              || (ENABLE_M && funct7 == 7'b0000001)))
                            trap_cause = 4'd2;
                    default:
                        if (!(funct7 == 7'b0000000 || (ENABLE_M && funct7 == 7'b0000001)))
                            trap_cause = 4'd2;
                endcase
                if (ENABLE_M && funct7 == 7'b0000001) begin // RV32M: result comes from muldiv_unit
                    is_muldiv  = 1;
                    result_src = 4'b1001;
                end
            end
            7'b0010011: begin // I-type ALU
                reg_write = 1;
                alu_src = 1;
                alu_op = 2'b10;
                // RV32 shamt is 5 bits: funct7[0] (shamt[5]) set means a 32..63 shift -> illegal (F10).
                if (b_imm) result_src = 4'b1011;
                else case (funct3)
                    3'b001: if (funct7 != 7'b0000000) trap_cause = 4'd2;                    // slli
                    3'b101: if (!(funct7 == 7'b0000000 || funct7 == 7'b0100000)) trap_cause = 4'd2; // srli/srai
                    default: ; // other I-type ops carry a 12-bit immediate, no funct7 field
                endcase
            end
            7'b1101111: begin // jal
                reg_write = 1;
                jump = 1;
                result_src = 4'b0010;
            end
            7'b1100111: begin // jalr
                reg_write = 1;
                alu_src = 1;
                jump = 1;
                jalr = 1;
                result_src = 4'b0010;
            end
            7'b1100011: begin // branch
                branch = 1;
                alu_op = 2'b01;
            end
            7'b0010111: begin // auipc
                reg_write = 1;
                result_src = 4'b0011;
            end
            7'b0110111: begin // lui
                reg_write = 1;
                result_src = 4'b0100;
            end
            7'b0001111: begin // MISC-MEM
                // FENCE (funct3 000) and FENCE.I (001, with Zifencei) are no-ops: one instruction
                // at a time, no cache, and a store to IMEM is visible to the very next fetch. The
                // other funct3 values are reserved: illegal, like any other unused encoding (F10).
                if (funct3 != 3'b000 && !(ENABLE_ZIFENCEI && funct3 == 3'b001))
                    trap_cause = 4'd2;
            end
            7'b1110011: begin // system (ecall, ebreak, mret, csr)
                if (funct3 == 3'b000) begin
                    // Exact encodings only (rs1 = rd = x0): every other funct12 (sret, uret,
                    // sfence.vma, ...) names a mode or unit this core doesn't have.
                    if (!rs1_rd_zero) trap_cause = 4'd2;
                    else case (funct12)
                        12'h000: trap_cause = (priv_mode == 2'b11) ? 4'd11 : 4'd8; // ecall
                        12'h001: trap_cause = 4'd3;                                // ebreak
                        12'h302: begin                                             // mret
                            if (priv_mode == 2'b11) is_mret = 1;
                            else trap_cause = 4'd2;      // mret illegal in U-mode
                        end
                        12'h105: begin                   // wfi
                            // Without interrupts a no-op. With them, M-mode waits for one;
                            // U-mode can't (the spec's bounded time limit, chosen as 0).
                            if (ENABLE_IRQ && priv_mode != 2'b11) trap_cause = 4'd2;
                            else is_wfi = ENABLE_IRQ;
                        end
                        default: trap_cause = 4'd2;
                    endcase
                end else if (funct3 == 3'b100) begin
                    trap_cause = 4'd2; // reserved SYSTEM encoding
                end else begin
                    // A CSR's lowest privilege is its address bits [9:8] (funct7[4:3]): M-mode
                    // reaches every CSR, U-mode only the user-level ones (00). Unknown CSRs,
                    // read-only writes and counter permission are checked in riscv_cpu.
                    if (priv_mode == 2'b11 || funct7[4:3] == 2'b00) begin
                        reg_write = 1;
                        result_src = 4'b0101;
                        is_csr = 1;
                    end else begin
                        trap_cause = 4'd2; // CSR above the current privilege
                    end
                end
            end
            7'b0001011: if (!ENABLE_PAC) trap_cause = 4'd2; else begin // custom-0: PAC
                is_pac = 1;
                if (funct7[0] == 1'b0) begin
                    // PACIA / PACDA: write the computed tag to rd
                    reg_write = 1;
                    result_src = 4'b0110;
                end
                // AUTIA / AUTDA: no reg write, trap handled in riscv_cpu
            end
            7'b0101011: if (!ENABLE_MTE) trap_cause = 4'd2; else begin // custom-1 MTE: IRG/STG/LDG (rs1 only)
                alu_src = 1; // src_b = imm (=0), so alu_result = rs1; rs2 can't corrupt the address
                case (funct3)
                    3'b000: begin reg_write = 1; result_src = 4'b0111; is_irg = 1; end // IRG rd,rs1
                    3'b001: is_stg = 1;                                                // STG rs1
                    3'b010: begin reg_write = 1; result_src = 4'b1000; is_ldg = 1; end // LDG rd,rs1
                    default: trap_cause = 4'd2;
                endcase
            end
            7'b0101111: if (!ENABLE_A) trap_cause = 4'd2; else begin // AMO: Zalrsc + Zaamo, word only
                // Address = rs1 (imm_ext is 0 for this opcode, alu_src = 1 keeps the ALU's add
                // equal to the AGU). aq/rl (funct7[1:0]) are ignored: one hart, in order.
                // SC and the AMOs are stores (misalign 6, PMP W, KTRR, MTE store check); an AMO
                // also reads (PMP R folded into its store verdict in pmp_unit) and returns
                // the old word through the load path. LR is a word load (is_load in riscv_cpu).
                alu_src = 1;
                reg_write = 1;
                result_src = 4'b0001;
                if (funct3 != 3'b010) trap_cause = 4'd2;
                else case (funct7[6:2])
                    5'b00010: if (funct12[4:0] != 5'b0) trap_cause = 4'd2; else is_lr = 1;
                    5'b00011: begin is_sc = 1; is_store = 1; result_src = 4'b1010; end
                    5'b00001, 5'b00000, 5'b00100, 5'b01100, 5'b01000,
                    5'b10000, 5'b10100, 5'b11000, 5'b11100: begin is_amo = 1; is_store = 1; end
                    default: trap_cause = 4'd2;
                endcase
            end
            7'b1011011: if (!ENABLE_GXF) trap_cause = 4'd2; else begin // custom-2: GXF genter/gexit/gret
                if (funct3 == 3'b000) begin
                    if (funct7 == 7'b0000000) begin // genter rs1 (M-mode only; nested G=1 caught in riscv_cpu)
                        if (priv_mode == 2'b11)
                            is_genter = 1;
                        else
                            trap_cause = 4'd2;
                    end else if (funct7 == 7'b0000001) begin // gexit (G=1 only, checked in riscv_cpu)
                        is_gexit = 1;
                    end else if (funct7 == 7'b0000010) begin // gret (GT=1 only, checked in riscv_cpu)
                        is_gret = 1;
                    end else begin
                        trap_cause = 4'd2;
                    end
                end else begin
                    trap_cause = 4'd2;
                end
            end
            default: begin
                if (is_fp) begin       // Zfinx
                    reg_write = 1;
                    result_src = 4'b1100;
                end else trap_cause = 4'd2; // anything else is illegal
            end
        endcase
    end

    // ALU operation decode
    always_comb begin
        case (alu_op)
            2'b00: alu_ctrl = 5'b00000; // add (loads, stores, jalr)
            2'b01: begin // branches
                case (funct3)
                    3'b000, 3'b001: alu_ctrl = 5'b00001; // sub (beq/bne)
                    3'b100, 3'b101: alu_ctrl = 5'b01000; // slt (blt/bge)
                    3'b110, 3'b111: alu_ctrl = 5'b01001; // sltu (bltu/bgeu)
                    default: alu_ctrl = 5'b00000;
                endcase
            end
            2'b10: begin // R-type / I-type ALU (RV32M is handled in muldiv_unit, not here)
                case (funct3)
                    3'b000: alu_ctrl = (funct7[5] && opcode[5]) ? 5'b00001 : 5'b00000;
                    3'b001: alu_ctrl = 5'b00101; // sll
                    3'b010: alu_ctrl = 5'b01000; // slt
                    3'b011: alu_ctrl = 5'b01001; // sltu
                    3'b100: alu_ctrl = 5'b00100; // xor
                    3'b101: alu_ctrl = funct7[5] ? 5'b00111 : 5'b00110; // sra / srl
                    3'b110: alu_ctrl = 5'b00011; // or
                    3'b111: alu_ctrl = 5'b00010; // and
                    default: alu_ctrl = 5'b00000;
                endcase
            end
            default: alu_ctrl = 5'b00000;
        endcase
    end
endmodule
