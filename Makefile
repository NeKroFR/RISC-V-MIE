PROGRAM ?= programs/hello_world

all: sim

help:
	@echo "RISC-V-MIE make targets:"
	@echo "  sim           Build PROGRAM and run it under Verilator (this is 'all', the default)"
	@echo "  test          Build+run every programs/* under Verilator; pass/fail as a real exit code"
	@echo "  bench         Cycle-count regression check vs scripts/bench_baseline.txt"
	@echo "  bench-regen   Rewrite the bench baseline from the current cycle counts"
	@echo "  synth         Per-module logic depth via yosys 'ltp' (needs 'pip install yowasp-yosys')"
	@echo "  clean         Remove build artifacts (hex, sim model, .synth_work)"
	@echo "  help          Show this list"
	@echo ""
	@echo "Variables:"
	@echo "  PROGRAM=programs/<name>   which program 'sim' builds+runs (default: hello_world)"
	@echo "  T=<name>                  restrict 'test'/'bench' to a single program"

build-program:
	@echo "Building program in $(PROGRAM)..."
	cd $(PROGRAM) && make
	@echo "Copying hex files to root..."
	cp $(PROGRAM)/imem.hex .
	cp $(PROGRAM)/dmem.hex .

sim: build-program
	@echo "Copying hex files to sim/verilator..."
	cp imem.hex dmem.hex sim/verilator/
	@echo "Running Verilator simulation..."
	cd sim/verilator && make sim

test:
	@bash scripts/run_tests.sh $(T)

bench:
	@bash scripts/bench.sh $(T)

bench-regen:
	@REGEN=1 bash scripts/bench.sh $(T)

# Per-module combinational logic depth (yosys ltp). Relative critical-path proxy, not ns.
# Needs yowasp-yosys (pip install yowasp-yosys) or a system yosys.
synth:
	@bash scripts/synth.sh

clean:
	cd $(PROGRAM) && make clean
	rm -f imem.hex dmem.hex
	rm -rf .synth_work
	cd sim/verilator && make clean

.PHONY: all help build-program sim test bench bench-regen synth clean
