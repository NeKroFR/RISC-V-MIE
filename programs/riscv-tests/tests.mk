# Authoritative list of vendored riscv-tests, from upstream isa/rv32ui/Makefrag
# (rv32ui_sc_tests) and isa/rv32um/Makefrag (rv32um_sc_tests). This is the single
# source of truth shared by the Makefile and run.sh.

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

# The rv32um tests: run.sh leaves them out on a core configuration without M (WITH_M=0).
M_TESTS := div divu mul mulh mulhsu mulhu rem remu
