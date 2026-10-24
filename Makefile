###############################################
#
# Makefile
#
###############################################

# Optional include to extend the makefile targets
-include ../styleguide/Makefile.in

# The Zig sources, test/ included.
ZIG_DIRS := src cli web test

.DEFAULT_GOAL := build

# `test` is also a directory name in this repo. Without this, make sees the
# directory, decides the target is up to date, and silently runs nothing.
.PHONY: build clean format-check test bench cli demo demo-cli web doc doc-serve

# Build the package.
build:
	zig build

# Clean the build artifacts.
clean:
	rm -rf .zig-cache zig-out

# Report what `format` would change, without writing anything.
#
# Separate from `format` so a check can run where mutating the tree is wrong —
# CI, or a pre-commit hook. Exits non-zero and names each offending file.
format-check:
	zig fmt --check .

# Run the complete registered test graph.
test:
	zig build test

# Run the general, diagnostic, and AOT benchmark suites.
bench:
	zig build benchmark -Doptimize=fast
	zig build bench-diagnostic -Doptimize=fast
	zig build bench-aot -Doptimize=fast

# Render a sample chat template through the CLI.
cli:
	zig build cli

# Serve the web playground at a random loopback port (ctrl-c to stop).
demo:
	zig build demo

# Render the markdown report once, from live process facts.
demo-cli:
	zig build run-demo

# Build the web playground.
web:
	zig build web

# Extend the canonical pre-commit gate with the benchmarks, both demos, and
# the web build.
validate: bench cli demo-cli web

# Generate the API documentation into zig-out/docs.
doc:
	zig build docs

# Serve the generated docs at http://localhost:8000 (ctrl-c to stop).
doc-serve: doc
	-open http://localhost:8000
	cd zig-out/docs && python3 -m http.server 8000
