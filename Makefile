NVIM ?= nvim

.PHONY: test helptags

# Run all tests, or some: make test FILES="tests/edit_spec.lua"
test:
	$(NVIM) --headless -u NONE -l tests/run.lua $(FILES)

# Fails on duplicate or broken tags in doc/docview.txt.
helptags:
	$(NVIM) --headless -u NONE -c "try | helptags doc | catch | echo v:exception | cquit | endtry" -c quit

.PHONY: bench

# Reproducible, headless benchmarks (tests/bench.lua). Runs: BENCH_RUNS=7, filter:
# BENCH_ONLY=markdown, another checkout: DOCVIEW_ROOT=.scratch/base make bench.
bench:
	$(NVIM) --headless -u NONE -l tests/bench.lua
