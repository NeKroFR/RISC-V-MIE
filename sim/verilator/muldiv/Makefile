# Differential test of muldiv_unit against a C model of RV32M (tb.cpp): exhaustive small
# operands, all pairs of 217 edge values, digit-targeted divides, random ops with resets in
# mid-op, and the exact documented latency of every op. A must-pass step of `make test`.
RTL_DIR = ../../../src/rtl
MUL_LAT = 2
DIV_LAT = 9
N ?= 200000

run:
	verilator --cc --exe --build --assert -Wno-fatal --build-jobs 0 --verilate-jobs 1 -CFLAGS -O2 \
	  -CFLAGS -DMULLAT=$(MUL_LAT) -CFLAGS -DDIVLAT=$(DIV_LAT) \
	  --Mdir obj_dir $(RTL_DIR)/muldiv_unit.sv tb.cpp -o tb
	./obj_dir/tb $(N)

clean:
	rm -rf obj_dir

.PHONY: run clean
