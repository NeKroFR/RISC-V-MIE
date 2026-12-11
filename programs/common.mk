# Shared build for programs/<name>/: the program's Makefile sets TARGET and SRCS (and MARCH if
# its default differs), then includes this file.
#
# A core configuration (configs/<name>.cfg, scripts/config.py) passes:
#   MARCH=<isa>          rv32i_zicsr without M, rv32im_zicsr with it
#   CFG_CFLAGS=-DCFG_..  the build's features, for programs that adapt to them (config_test)
# libgcc is linked so that C code still multiplies and divides (in software) without M.

MARCH      ?= rv32im_zicsr
# A program that must stay 32-bit (it reads its own instruction words) sets NO_RVC = 1.
ifeq ($(NO_RVC),1)
override MARCH := $(shell echo '$(MARCH)' | sed 's/^\(rv32[a-z]*\)c/\1/')
endif
CFG_CFLAGS ?=

OBJS     := $(SRCS:.c=.o)
OBJS     := $(OBJS:.s=.o)
OBJS     := $(OBJS:.S=.o)

CC       := riscv64-unknown-elf-gcc
OBJCOPY  := riscv64-unknown-elf-objcopy

CFLAGS   := -march=$(MARCH) -mabi=ilp32 -ffreestanding -nostdlib -Os -Wall -Wextra
CFLAGS   += -mno-relax $(CFG_CFLAGS)
# Compressed code (C in MARCH's single-letter part): start.s's trap handlers then skip a
# trapping instruction by its length, 2 or 4, rather than 4 (.if RVC). A program that must
# stay 32-bit sets NO_RVC = 1 (above).
RVC      := $(if $(findstring c,$(word 1,$(subst _, ,$(MARCH)))),1,0)
CFLAGS   += -Wa,--defsym,RVC=$(RVC)
LDFLAGS  := -T linker.ld -Wl,--no-relax -Wl,-m,elf32lriscv
LDLIBS   := -lgcc

all: imem.hex dmem.hex

# Rebuild when the flags (the configuration) change: the stamp only moves when they differ.
cfg.stamp: FORCE
	@echo '$(CFLAGS)' | cmp -s - $@ || echo '$(CFLAGS)' > $@

$(TARGET).elf: $(OBJS) linker.ld
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $(OBJS) $(LDLIBS)

%.o: %.c cfg.stamp
	$(CC) $(CFLAGS) -c $< -o $@

%.o: %.s cfg.stamp
	$(CC) $(CFLAGS) -c $< -o $@

%.o: %.S cfg.stamp
	$(CC) $(CFLAGS) -c $< -o $@

imem.hex: $(TARGET).elf
	$(OBJCOPY) --only-section=.text* -O verilog --verilog-data-width=4 $< $@

dmem.hex: $(TARGET).elf
	$(OBJCOPY) --only-section=.rodata* --only-section=.data* \
	           --change-addresses=-0x80000000 \
	           -O verilog --verilog-data-width=4 $< $@ || \
	           echo "@00000000 00000000" > $@

clean:
	rm -f $(OBJS) $(TARGET).elf *.hex cfg.stamp

.PHONY: all clean FORCE
