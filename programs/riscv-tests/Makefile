# Builds each vendored riscv-tests .S file into its own imem.hex/dmem.hex, one
# subdirectory per test (build/<name>/). Run all of them with ./run.sh (see
# devdocs/phases/phase-V-verification.md V.3 and NOTICE.md for what this is).

TESTS := add addi beq lw sw lui jal simple mul div

CC      := riscv64-unknown-elf-gcc
OBJCOPY := riscv64-unknown-elf-objcopy
CFLAGS  := -march=rv32im_zicsr -mabi=ilp32 -mno-relax -nostdlib -nostartfiles \
           -Ivendor/isa -Ienv
LDFLAGS := -T env/link.ld -Wl,--no-relax -Wl,-m,elf32lriscv

all: $(addprefix build/, $(addsuffix /imem.hex, $(TESTS)))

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
