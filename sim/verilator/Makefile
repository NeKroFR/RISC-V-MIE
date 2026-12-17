TOP_MODULE = Top
RTL_DIR    = ../../src/rtl
# mie_pkg.sv must elaborate before anything that imports it — list packages first,
# then everything else alphabetically.
V_PKGS     = $(RTL_DIR)/mie_pkg.sv
V_SOURCES  = $(V_PKGS) $(filter-out $(V_PKGS),$(shell find $(RTL_DIR) -name '*.sv' | sort))

# Core configuration (riscv_cpu parameters), e.g. VPARAMS="-GENABLE_PAC=0 -GENABLE_GXF=0".
# Give each configuration its own OBJ_DIR so builds don't overwrite each other.
VPARAMS ?=
OBJ_DIR ?= obj_dir

VERILATOR_FLAGS = -Wall --cc --exe --build --build-jobs 0 --verilate-jobs 1 --assert --Mdir $(OBJ_DIR) $(VPARAMS) \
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
	./$(OBJ_DIR)/V$(TOP_MODULE)

clean:
	rm -rf obj_dir/ obj_dir_*/ *.vcd *.hex

.PHONY: build sim clean
