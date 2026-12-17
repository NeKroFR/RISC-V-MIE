# Differential test of fpu_unit (Zfinx) against the host's IEEE single precision (tb.cpp): edge
# and random vectors in all five rounding modes, results, flags and the documented latency of
# every op. A must-pass step of `make test` on builds with Zfinx.
RTL_DIR = ../../../src/rtl
N ?= 100000

run:
	verilator --cc --exe --build --assert -Wno-fatal --build-jobs 0 --verilate-jobs 1 \
	  -CFLAGS "-O1 -frounding-math -ffp-contract=off" \
	  --Mdir obj_dir $(RTL_DIR)/fpu_unit.sv tb.cpp -o tb
	./obj_dir/tb $(N)

clean:
	rm -rf obj_dir

.PHONY: run clean
