TOP_MODULE = Top
RTL_DIR    = ../../src/rtl
# mie_pkg.sv must elaborate before anything that imports it — list packages first,
# then everything else alphabetically.
V_PKGS     = $(RTL_DIR)/mie_pkg.sv
V_SOURCES  = $(V_PKGS) $(filter-out $(V_PKGS),$(shell find $(RTL_DIR) -name '*.sv' | sort))

VERILATOR_FLAGS = -Wall --cc --exe --build -j 0 --assert \
                  --top-module $(TOP_MODULE) \
                  -Wno-DECLFILENAME \
                  -Wno-WIDTHEXPAND \
                  -Wno-UNUSEDSIGNAL \
                  -Wno-UNUSEDPARAM \
                  -Wno-PINMISSING \
                  -Wno-CASEINCOMPLETE \
                  --x-initial unique \
                  tb.cpp $(V_SOURCES)

build:
	@echo "Found $(words $(V_SOURCES)) .sv files"
	verilator $(VERILATOR_FLAGS)

sim: build
	@echo "Simulation running..."
	./obj_dir/V$(TOP_MODULE)

clean:
	rm -rf obj_dir/ *.vcd *.hex

.PHONY: build sim clean
