PROGRAM ?= programs/hello_world

all: sim

help:
	@echo "RISC-V-MIE make targets:"
	@echo "  sim           Build PROGRAM and run it under Verilator (this is 'all', the default)"
	@echo "  test          Build+run every programs/* under Verilator; pass/fail as a real exit code"
	@echo "  test-configs  'make test' on every profile in configs/ (one model build each)"
	@echo "  config-sweep  Build the core with each feature off (and all off), run config_test on each"
	@echo "  config-pairs  make test on ~20 builds that contain every pair of settings (long)"
	@echo "  bench         Cycle-count regression check vs scripts/bench_baseline.txt"
	@echo "  bench-regen   Rewrite the bench baseline from the current cycle counts"
	@echo "  synth         Per-module logic depth via yosys 'ltp' (needs 'pip install yowasp-yosys')"
	@echo "  synth-top     Whole-core depth + cells per endpoint, per configuration (~1-3 min)"
	@echo "  opbench       Per-op-class latency in cycles (PAC, MUL/DIV, traps, GXF, MTE)"
	@echo "  profile       Cycle breakdown per program (stalls, traps, loads/stores)"
	@echo "  equiv         Formal equivalence of the working-tree core vs REF (default HEAD)"
	@echo "  equiv-selftest Check that make equiv rejects known-bad mutants (several min)"
	@echo "  diagrams      Re-render the doc figures in docs/img (needs d2)"
	@echo "  clean         Remove build artifacts (hex, sim model, .synth_work)"
	@echo "  help          Show this list"
	@echo ""
	@echo "Variables:"
	@echo "  PROGRAM=programs/<name>   which program 'sim' builds+runs (default: hello_world)"
	@echo "  T=<name>                  restrict 'test'/'bench' to a single program"
	@echo "  CONFIG=<profile>          core configuration for 'test'/'synth-top' (configs/<profile>.cfg, default full)"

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
	@CONFIG=$(or $(CONFIG),full) bash scripts/run_tests.sh $(T)

# Every profile in configs/, one after the other; fails if any profile fails.
test-configs:
	@rc=0; for c in $$(python3 scripts/config.py list); do \
	    CONFIG=$$c bash scripts/run_tests.sh || rc=1; done; exit $$rc

# One Verilator build per configuration (a few minutes): built-in features work, built-out
# ones trap illegal. C=<name ...> restricts it (names in scripts/config_sweep.sh).
config-sweep:
	@bash scripts/config_sweep.sh $(C)

# make test on a set of mixed configurations in which every valid pair of settings occurs.
# C="pw03 pw17" runs only those.
config-pairs:
	@python3 scripts/config_pairs.py .config_pairs
	@export CONFIG_DIR="$(CURDIR)/.config_pairs"; rc=0; bad=""; \
	for c in $(or $(C),$$(python3 scripts/config.py list)); do \
	    CONFIG=$$c bash scripts/run_tests.sh || { rc=1; bad="$$bad $$c"; }; done; \
	if [ $$rc = 0 ]; then echo "== config pairs OK =="; else echo "== config pairs FAILED:$$bad =="; fi; exit $$rc

bench:
	@bash scripts/bench.sh $(T)

bench-regen:
	@REGEN=1 bash scripts/bench.sh $(T)

# Per-module combinational logic depth (yosys ltp). Relative critical-path proxy, not ns.
# Needs yowasp-yosys (pip install yowasp-yosys) or a system yosys.
synth:
	@bash scripts/synth.sh

# Whole-core depth and cells (riscv_cpu flattened), per endpoint, for several configurations.
# Default: the ks-fast metric only; ADDERS=ks-fast,ks,ripple for all three mappings.
synth-top:
	@python3 scripts/synth_top.py --adders $(or $(ADDERS),ks-fast) $(if $(CONFIG),--config $(CONFIG))

# Depth and cells of every profile (or CONFIG=a,b) against scripts/synth_baseline.txt.
synth-check:
	@python3 scripts/synth_check.py $(if $(CONFIG),--config $(CONFIG)) $(if $(UPDATE),--update)

opbench:
	@bash scripts/opbench.sh

profile:
	@bash scripts/profile.sh $(T)

# Formal equivalence (yosys equiv_*) of riscv_cpu vs a git ref, for register-preserving
# refactors. REF=<git-ref> to pick the gold side; BBOX= to un-blackbox the leaf engines.
equiv:
	@ch=""; if [ -n "$(CONFIG)" ]; then \
	    ch="$$(python3 scripts/config.py $(CONFIG) chparam)" || exit 2; fi; \
	    CHPARAM="$$ch" bash scripts/equiv.sh $(or $(REF),HEAD)

# make equiv on every profile: each build, not only the default one, must be unchanged.
equiv-configs:
	@rc=0; for c in $$(python3 scripts/config.py list); do echo "== profile $$c"; \
	    $(MAKE) --no-print-directory equiv CONFIG=$$c REF=$(or $(REF),HEAD) || rc=1; done; exit $$rc

# Self-test of the equivalence checker: known-bad mutants of REF (default HEAD) must be rejected.
equiv-selftest:
	@bash scripts/equiv_selftest.sh $(or $(REF),HEAD)

diagrams:
	@bash scripts/diagrams.sh

clean:
	cd $(PROGRAM) && make clean
	rm -f imem.hex dmem.hex
	rm -rf .synth_work .synth_top
	cd sim/verilator && make clean

.PHONY: all help build-program sim test test-configs config-sweep config-pairs bench bench-regen synth synth-top synth-check equiv-configs opbench profile equiv equiv-selftest diagrams clean
