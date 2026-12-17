# Builds each vendored riscv-tests .S file into its own imem.hex/dmem.hex, one
# subdirectory per test (build/<name>/). Run all of them with ./run.sh (see
# devdocs/phases/phase-V-verification.md V.3 and NOTICE.md for what this is).

include tests.mk

CC      := riscv64-unknown-elf-gcc
OBJCOPY := riscv64-unknown-elf-objcopy
# The optional suites need their extension in -march (C is per test: rvc.S turns it on itself).
MARCH   := rv32im_zicsr_zifencei
CFLAGS   = -march=$(MARCH) -mabi=ilp32 -mno-relax -nostdlib -nostartfiles \
           -Ivendor/isa -Ienv
LDFLAGS := -T env/link.ld -Wl,--no-relax -Wl,-m,elf32lriscv

OPT_TESTS := $(A_TESTS) $(C_TESTS) $(ZBA_TESTS) $(ZBB_TESTS) $(ZBS_TESTS) $(ZFINX_TESTS)
hex = $(addprefix build/, $(addsuffix /imem.hex, $(1)))

all: $(call hex, $(TESTS) $(OPT_TESTS))

$(call hex, $(A_TESTS)):     MARCH := rv32ima_zicsr_zifencei
$(call hex, $(C_TESTS)):     MARCH := rv32imac_zicsr_zifencei
$(call hex, $(ZBA_TESTS) $(ZBB_TESTS) $(ZBS_TESTS)): MARCH := rv32im_zicsr_zifencei_zba_zbb_zbs
$(call hex, $(ZFINX_TESTS)): MARCH := rv32im_zicsr_zifencei_zfinx

build/%/imem.hex build/%/dmem.hex &: vendor/isa/%.S env/riscv_test.h env/link.ld
	@mkdir -p build/$*
	$(CC) $(CFLAGS) $(LDFLAGS) -o build/$*/test.elf $<
	$(OBJCOPY) --only-section=.text* -O verilog --verilog-data-width=4 build/$*/test.elf build/$*/imem.hex
	$(OBJCOPY) --only-section=.rodata* --only-section=.data* \
	           --change-addresses=-0x80000000 \
	           -O verilog --verilog-data-width=4 build/$*/test.elf build/$*/dmem.hex || \
	           echo "@00000000 00000000" > build/$*/dmem.hex

clean:
	rm -rf build

.PHONY: all clean
