###############################################
#
# Makefile
#
###############################################

.DEFAULT_GOAL := build

# `test` is also a directory name in this repo. Without this, make sees the
# directory, decides the target is up to date, and silently runs nothing.
.PHONY: build clean format format-check lint test bench cli demo demo-cli doc doc-serve validate

# Build the package.
build:
	zig build

# Clean the build artifacts.
clean:
	rm -rf .zig-cache zig-out

# Format the Zig sources in place.
#
# The whole tree, because there is one language here: `zig fmt` walks from the
# working directory and skips .zig-cache and zig-out on its own. The styleguide
# submodule holds no Zig, so it is untouched.
format:
	zig fmt .

# Report what `format` would change, without writing anything.
#
# Separate from `format` so a check can run where mutating the tree is wrong —
# CI, or a pre-commit hook. Exits non-zero and names each offending file.
format-check:
	zig fmt --check .

# Lint the Zig sources: token-level style, then the rule set in styleguide/.
#
# Both halves gate. `zlint --deny-warnings` turns its warnings into a non-zero
# exit; `zlintpre` cannot, because its own exit status reports whether it could
# read the files rather than what it found — so its summary line is what gets
# checked. The tree is clean, and this target is what keeps it that way.
lint:
	@output=$$(zlintpre 2>&1); echo "$$output"; \
	echo "$$output" | grep -q 'found 0 failures' || { echo "lint: zlintpre findings above"; exit 1; }
	zlint -c styleguide --deny-warnings

# Run the complete registered test graph.
test:
	zig build test

# Run the general, diagnostic, and AOT benchmark suites.
bench:
	zig build benchmark -Doptimize=ReleaseFast
	zig build bench-diagnostic -Doptimize=ReleaseFast
	zig build bench-aot -Doptimize=ReleaseFast

# Render a sample chat template through the CLI.
cli:
	zig build cli

# Serve the web playground at a random loopback port (ctrl-c to stop).
demo:
	zig build demo

# Render the markdown report once, from live process facts.
demo-cli:
	zig build run-demo

# Generate the API documentation into zig-out/docs.
doc:
	zig build docs

# Serve the generated docs at http://localhost:8000 (ctrl-c to stop).
doc-serve: doc
	-open http://localhost:8000
	cd zig-out/docs && python3 -m http.server 8000

# Full pre-commit gate from a clean tree: format, lint, build, test, then the
# benchmarks and both demos.
#
# Sub-makes rather than prerequisites — the reference states the same sequence as
# `validate: clean format lint build test`, but prerequisites carry no ordering
# under `make -j`, and every step here depends on the one before it. A sub-make
# per line is ordered by construction, and a failure stops the run.
#
# **`format` rewrites sources.** That is what a pre-commit gate is for, and it is
# what the reference does; `format-check` is the non-mutating alternative if this
# ever needs to run somewhere the tree must not change.
#
# `lint` reports and does not fail — see its own comment for why.
validate:
	$(MAKE) clean
	$(MAKE) format
	$(MAKE) lint
	$(MAKE) build
	$(MAKE) test
	$(MAKE) bench
	$(MAKE) cli
	$(MAKE) demo-cli
	zig build web
	@echo "done"
