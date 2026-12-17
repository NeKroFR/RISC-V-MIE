# Differential test of pmp_unit against a C model (tb.cpp) at each match-tree size (NP = 4, 8,
# 16): random overlapping TOR/NA4/NAPOT/OFF entries, L bits, M/U fetch and data privilege,
# SPRR on/off, random APRR masks. Checks the fetch (both halves: FETCH_HI)/load/store faults
# and the raw-vs-overlay split. A must-pass step of `make test`.
RTL_DIR = ../../../src/rtl
N ?= 300000

run: run4 run8 run16

run%:
	verilator --cc --exe --build --assert -Wno-fatal --build-jobs 0 --verilate-jobs 1 -CFLAGS -O2 -CFLAGS -DNPV=$* \
	  -GNP=$* -GFETCH_HI=1 --top-module pmp_unit --Mdir obj_dir$* $(RTL_DIR)/pmp_unit.sv tb.cpp -o tb
	./obj_dir$*/tb $(N)

clean:
	rm -rf obj_dir4 obj_dir8 obj_dir16

.PHONY: run clean
