# Exhaustive test of the Zca decompressor (rvc_expand): every 16-bit encoding, checked against
# the GNU disassembler (rvc_check.py). A must-pass step of `make test` on a build with C.
RTL_DIR = ../../../src/rtl

run: obj_dir/tb
	./obj_dir/tb > obj_dir/expand.txt
	python3 ../../../scripts/rvc_check.py obj_dir/expand.txt

obj_dir/tb: $(RTL_DIR)/rvc_expand.sv tb.cpp
	verilator --cc --exe --build --assert -Wno-fatal --build-jobs 0 --verilate-jobs 1 --top-module rvc_expand \
	  --Mdir obj_dir $(RTL_DIR)/rvc_expand.sv tb.cpp -o tb

clean:
	rm -rf obj_dir

.PHONY: run clean
