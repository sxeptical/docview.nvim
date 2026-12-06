NVIM ?= nvim

.PHONY: test helptags dist test-dist

# Run all tests, or some: make test FILES="tests/edit_spec.lua"
test:
	$(NVIM) --headless -u NONE -l tests/run.lua $(FILES)

# Build the minified release in dist/ (the selftest runs first).
dist:
	$(NVIM) -l tools/dist.lua --selftest
	$(NVIM) -l tools/dist.lua

# Run the tests against dist/ instead of the repository.
test-dist: dist
	DOCVIEW_ROOT=dist $(NVIM) --headless -u NONE -l tests/run.lua $(FILES)

# Fails on duplicate or broken tags in doc/docview.txt.
helptags:
	$(NVIM) --headless -u NONE -c "try | helptags doc | catch | echo v:exception | cquit | endtry" -c quit

.PHONY: bench

# Reproducible, headless benchmarks (tests/bench.lua). Runs: BENCH_RUNS=7, filter:
# BENCH_ONLY=markdown, another checkout: DOCVIEW_ROOT=.scratch/base make bench.
bench:
	$(NVIM) --headless -u NONE -l tests/bench.lua
