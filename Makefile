# Runs the installed nvim and stylua. For an installed plenary.nvim: make tests PLENARY=<path>
# For one file: make tests TESTS=locals_spec.lua
DEPDIR ?= .test-deps
PLENARY ?= $(DEPDIR)/plenary.nvim

.PHONY: tests
tests: $(PLENARY)
	PLENARY=$(PLENARY) nvim --headless --clean -u scripts/minimal_init.lua \
		-c "PlenaryBustedDirectory tests/$(TESTS) { minimal_init = './scripts/minimal_init.lua', timeout = 180000 }"

$(DEPDIR)/plenary.nvim:
	git clone --filter=blob:none https://github.com/nvim-lua/plenary.nvim $@

.PHONY: format
format:
	stylua .

.PHONY: clean
clean:
	rm -rf $(DEPDIR)
