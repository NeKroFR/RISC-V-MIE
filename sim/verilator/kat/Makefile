RTL_DIR = ../../../src/rtl

VERILATOR_FLAGS = -Wall --binary --build-jobs 0 --verilate-jobs 1 --top-module qarma64_tb \
                   -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-BLKSEQ \
                   --x-initial unique \
                   $(RTL_DIR)/qarma64.sv qarma64_tb.sv

run:
	verilator $(VERILATOR_FLAGS)
	./obj_dir/Vqarma64_tb

clean:
	rm -rf obj_dir

.PHONY: run clean
