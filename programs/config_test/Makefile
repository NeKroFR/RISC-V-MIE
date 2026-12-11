TARGET   := config_test
SRCS     := main.c start.s

OBJS     := $(SRCS:.c=.o)
OBJS     := $(OBJS:.s=.o)

CC       := riscv64-unknown-elf-gcc
OBJCOPY  := riscv64-unknown-elf-objcopy

CFLAGS   := -march=rv32i_zicsr -mabi=ilp32 -ffreestanding -nostdlib -Os -Wall -Wextra
CFLAGS   += -mno-relax
# The build's feature set (CFG_M, CFG_PAC, ... see main.c); defaults are the full core.
# rv32i on purpose: the program must run on every configuration, M included or not.
CFLAGS   += $(CFG_CFLAGS)
LDFLAGS  := -T linker.ld -Wl,--no-relax -Wl,-m,elf32lriscv

all: imem.hex dmem.hex

$(TARGET).elf: $(OBJS) linker.ld
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $(OBJS)

# Rebuild when the flags (the configuration) change: the stamp only moves when they differ.
cfg.stamp: FORCE
	@echo '$(CFLAGS)' | cmp -s - $@ || echo '$(CFLAGS)' > $@

%.o: %.c cfg.stamp
	$(CC) $(CFLAGS) -c $< -o $@

%.o: %.s cfg.stamp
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
