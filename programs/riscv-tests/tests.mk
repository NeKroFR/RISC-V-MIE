# Authoritative list of vendored riscv-tests, from upstream isa/rv32u*/Makefrag. This is the
# single source of truth shared by the Makefile and run.sh.

# rv32ui and rv32um.
TESTS := simple add addi and andi auipc beq bge bgeu blt bltu bne fence fence_i jal jalr lb lbu lh lhu lw ld_st lui ma_data or ori sb sh sw st_ld sll slli slt slti sltiu sltu sra srai srl srli sub xor xori div divu mul mulh mulhsu mulhu rem remu

# Tests that are vendored and built but deliberately not part of the pass gate.
# Put one "# <name>: <reason>" comment per exclusion.
#
# ma_data: the core traps on misaligned load/store (cause 4/6, documented design
#   choice, audit F8). Upstream expects misaligned accesses to succeed or be
#   emulated by the environment's trap handler; this env does neither.
# fence_i: the test copies code into .data (0x8000xxxx) and jalr's there. This
#   Harvard IMEM/DMEM split cannot execute from the data region (a fetch outside IMEM
#   is an instruction access fault, cause 1, audit F12), so upstream's flat-memory
#   self-modifying-code test cannot run here.
EXCLUDED := ma_data fence_i

# The rv32um tests: run.sh leaves them out on a core configuration without M.
M_TESTS := div divu mul mulh mulhsu mulhu rem remu

# One suite per optional extension; run.sh runs those the core configuration has.
A_TESTS := amoadd_w amoand_w amomax_w amomaxu_w amomin_w amominu_w amoor_w amoswap_w amoxor_w lrsc
C_TESTS := rvc
ZBA_TESTS := sh1add sh2add sh3add
ZBB_TESTS := andn clz cpop ctz max maxu min minu orc_b orn rev8 rol ror rori sext_b sext_h xnor zext_h
ZBS_TESTS := bclr bclri bext bexti binv binvi bset bseti
ZFINX_TESTS := fadd fclass fcmp fcvt fcvt_w fdiv fmadd fmin move recoding
