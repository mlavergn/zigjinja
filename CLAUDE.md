# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Scope

This is `zigjinja` — a Jinja2-compatible template engine in pure Zig, modeled on `vibe-jinja` by Gremlinlabs. It is its own git repository with its own remote.

`src/` is the library. `cli/` and `web/` are two demo front ends over one fixture in `fixtures/`, and `test/` is the suite. The published module is `zigjinja`, rooted at `src/root.zig`.


## Toolchain

Zig **0.17.1**, declared as `minimum_zig_version` in `build.zig.zon` and what is installed. The port from 0.16.0 is complete: every build step passes, **855 tests across 100 steps** are green, and `bench-check` still gates.

Two decisions from that migration constrain how you write new code here:

- **Clock reads and filesystem calls borrow the process-global `Io`**, written inline as `std.Io.Threaded.global_single_threaded.io()`. 0.16 needs an `std.Io` for both, but this library's public surface — `Environment.init(allocator)`, `FileSystemLoader.init(allocator, searchpath)`, the filter and test callback ABIs — carries only an allocator, and threading `Io` down to them would change the published API rather than migrate it. Accepting a caller-supplied `Io` would be strictly better and is the open decision here; it breaks every constructor, so it is the user's call, not a refactor to make in passing.
- **Time lives in `src/time.zig`**, exported as `zigjinja.time`, and deliberately kept its pre-0.16 semantics — wall clock included — so the migration changed no behaviour. `timestamp`/`milliTimestamp`/`nanoTimestamp` deliberately mirror the `std.time` functions they replaced, name for name, so call sites read the same minus the `std.` prefix. `time.Timer` replaces the removed `std.time.Timer` over the monotonic clock — `start`, `elapsedNs`/`elapsedMs`/`elapsedUs`, `reset`; `aot_bench.zig` keeps the timer it always had. Resolution measured at ~41.67ns on Apple Silicon, matching what `std.time.Timer` gave, which matters because `comparison_bench.zig` times renders of the same order. `time.fixed_timestamp`, when set, pins what `timestamp` returns; llamazig's diff harness sets it so `strftime_now` cannot tick between the two engines' renders.

**`root.zig` ends with `test { testing.refAllDecls(@This()); }`, and that line is load-bearing.** Zig analyses lazily, so without it `zig build test` compiles almost nothing under `src/` — it was passing 620 tests while three library files held outright compile errors, the textbook green-because-nothing-ran failure. Adding it surfaced them immediately and raised the count to 664. Do not remove it, and note it still is not total: a `pub fn` that no test calls is never analysed even with it, which is how `BufferedOutput.writeFloat` kept a call to the removed `std.fmt.formatFloat` long after everything else was migrated. When a function has no caller, give it a test or expect it to rot.

Two pre-existing inconsistencies were left alone rather than folded into the migration, because fixing either changes behaviour:

- **`FileSystemLoader`'s auto-reload check compares nanoseconds against seconds.** `stat.mtime` is nanoseconds since the epoch; the `last_modified` it is compared against comes from `time.timestamp()`. The comparison has been wrong since before 0.16 — it is faithfully still wrong.
- **`aot_bench`'s SIMD section reports `0.000µs` and `infx`/`nanx` speedups.** It discards each result with `_ =` and nothing survives ReleaseFast dead-code elimination; it needs a `doNotOptimizeAway`, not a clock fix.

## Commands

```sh
zig build                       # static lib + the chat-template CLI exe
zig build test                  # the authoritative complete test graph
zig build test:unit             # unit tests only
zig build test:integration      # integration tests only
zig build test --summary all    # show every executed/cached step
```

Focused suites, each also folded into `test` and its group: `test:control_flow`, `test:macros`, `test:set_with`, `test:filter_block`, `test:raw_blocks`, `test:autoescape`, `test:regression`, `test:filters`, `test:huggingface`, `test:production`, `test:qwen-fixed`, `test:qwen3-coder-next`, `test:slice`, `test:llama`, `test:async`, `test:demo`. `zig build --help` is the live list.

The demos, over `fixtures/report.md.jinja`:

```sh
zig build run-demo              # render the markdown report to stdout
zig build run-demo -- --context # print the JSON context instead
zig build demo                  # serve the web playground (ctrl-c to stop)
zig build cli-demo              # build the walkthrough without running it
zig build web                   # build the playground without serving it
```

Both report which execution backend ran, read from `CompiledTemplate.bytecode`. That holds because the demos never activate a provenance or stats record, which would make `render` walk the AST regardless. That is the only place in the repo that choice is visible to a human, and the playground shows it flipping live when an edit trips the fallback list.

Formatting and linting, both of which gate:

```sh
make format                     # zig fmt build.zig, ZIG_DIRS (src cli web test), build.zig.zon
make format-check               # report without writing
make lint                       # zlint -c ../styleguide -S --deny-warnings, fails on findings and warnings
make validate                   # clean -> format -> lint -> build -> test -> bench -> demos
make doc                        # zig build docs: autodoc into zig-out/docs
```

`format`, `lint` and `validate` come from `../styleguide/Makefile.in`; a new source directory goes in `ZIG_DIRS` in the Makefile. The tree is clean under both; keep it that way rather than adding suppressions.

## Style

`../styleguide/ZIGSTYLE.md` governs, and the linter checks only part of it. What the linter cannot see, and the tree now holds to:

- **Every `pub` declaration, and every field of a public struct, has a `///` comment (E.1)**: what it does, not how; then a blank `///`, one `` - `name`: `` bullet per parameter and a `- Returns:` line for anything not `void`. Every file under `src/`, `cli/` and `web/` opens with a `//!`. The autodoc from `make doc` is built from these, so a new public function without them is unfinished.
- No namespace shorteners (B.4.a): `std.testing.expect`, never `const testing = std.testing`. Tests too.
- Tests sit below the `// ---` / `// Unit Tests` divider (E.4.a); private constants are snake_case (C.2).
- Tests take `std.testing.allocator` (E.4.a, D.2.b). The one exception builds its own, because `test/unit/environment.zig` is asserting which allocator frees what. Benchmark `main`s take `init.gpa`.
- **`cli/` and `web/` hold to everything `src/` is excused from below**: barrels, one primary struct per file with its supporting types above it, `const Self = @This();` in every struct, `*const Self` for read-only methods. A struct that stores an allocator never asks for one again (D.2.b), so `deinit` takes only `self`; what still takes an `allocator` has no `self` yet (`init`, `Facts.readUser`, `Facts.readEntries`, `Facts.listEntries`, `Server.portFrom`) or is stateless (`Facts.release`, `Report.render`).
- **Every file in `cli/` and `web/` declares a scoped logger, and only entry points trace (D.3.a)**: `std.log.scoped(.zigjinja_demo_<file>)` or `.zigjinja_web_<file>`, then `log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name })` as the first line of `main`, of the once-per-process lifecycle (`Server.init`/`deinit`, `Handler.init`/`deinit`), and of `Server.run`. Helpers, request handlers, per-connection paths and conversions do not trace, and neither does the lifecycle of a type the server makes per request (`Facts`, `Outcome`, `Reply`): a debug build logs `debug` by default, so a trace there would print once per request. A file with nothing to trace (both barrels, `options.zig`, `page.zig`, `report.zig`, `reply.zig`) keeps its logger with `_ = log;` and `// Nothing here does I/O to trace.` in its test block. Diagnostic `log.debug`s on failure paths (`accept failed`, `render failed`, `listing unavailable`) are not entry traces and stay. A debug run of the CLI demo prints one line to standard error; standard output stays clean, and `-Doptimize=fast` compiles them out.

These rules are deliberately not applied, each because the published API or the hot path depends on it. Do not "fix" them in passing:

- **`src/` is not restructured to the barrel, one-struct-per-file, and struct-as-namespace rules (B.1, B.2, B.4.b, C.1).** `root.zig` is the published module path, its files import their siblings directly, and several hold more than one public type or a free function (`compiler.compile`, `json_value.toValue`). Callers bind those paths: llamazig reaches `jinja.provenance.active`, `jinja.compiler.compile`, `jinja.json_value.toValue` and more. `cli/` and `web/` do follow these rules.
- **The public `SCREAMING_CASE` constants and snake_case public enum variants stay**: `defaults.zig`'s `BLOCK_START_STRING` family, `sandbox.zig`'s `UNSAFE_*` lists, `ValuePool.TRUE`, `NodeType`'s `.for_loop`/`.filter_block`, `BinaryOp`'s `.floor_div`, `Value`'s `.test_fn`. C.2 would rename them, which breaks every outside caller. The owner chose to keep them (November 2026). New public names follow C.2.
- **`src/` has no scoped loggers and no `@src()` entry tracing (D.3.a).** One trace per call on the render path is exactly the cost `bench-check` exists to catch. `cli/` and `web/` log.
- **The library takes no `std.Io` (D.1.a)**; see *Toolchain* above. Changing that is an open decision for the owner.
- **`src/`'s `deinit(self, allocator)` signatures (D.2.a, D.2.b) and the `SCREAMING_CASE` variants of `TokenKind` and `Opcode` (C.2) are also left as they are**, for the same reason: they are public, and `Value` has no field to store an allocator in. Unlike the rest of this list, the owner has not ruled on these two.

There is no `-Dtest-filter`. **A single test file is the narrowest unit you can run**, via its own step or by pointing `zig test` at the file. Adding a new step is the way to narrow further.

Benchmarks require `ReleaseFast` — numbers from a Debug build are meaningless:

```sh
zig build benchmark        -Doptimize=ReleaseFast   # general engine suite
zig build bench-diagnostic -Doptimize=ReleaseFast   # per-scenario diagnostics
zig build bench-aot        -Doptimize=ReleaseFast   # AOT vs runtime compilation
zig build bench-compare    -Doptimize=ReleaseFast   # vs the Python reference
zig build bench-check      -Doptimize=ReleaseFast   # gate: must beat Python on all four
```

**`bench-check` compares against a JSON file, not against Python.** `test/benchmarks/python_reference.json` is checked in; `bench-check` fails unless Zig Jinja wins on both average and median for all four render scenarios. Regenerate the reference on *this* machine immediately before comparing, and run the two steps sequentially — the Python script rewrites the JSON that the Zig step reads:

```sh
python3 test/benchmarks/benchmark_python.py       # or PYTHONPATH=../references/jinja/src
zig build bench-compare -Doptimize=ReleaseFast
zig build bench-check   -Doptimize=ReleaseFast
```

A Zig run compared against a JSON produced on another machine is not a measurement. `test/README.md` has the before/after protocol for touching a render hot path.

## Architecture

The pipeline is `lexer → parser → nodes (AST) → optimizer → compiler → execution`, and **execution has two backends that must agree**:

- `src/lexer.zig` tokenizes; `src/simd_utils.zig` vectorizes the delimiter scan (`{{`, `{%`, `{#`).
- `src/parser.zig` (3.7k lines) builds the AST in `src/nodes.zig`. AST nodes carry their own `eval` methods — the tree *is* the interpreter.
- `src/optimizer.zig` runs constant folding and friends over the AST before execution.
- `src/compiler.zig` produces a `CompiledTemplate` that holds an optional `Bytecode`. If bytecode is present, `render` runs the VM; otherwise it walks the AST.
- `src/bytecode.zig` is a facade over `bytecode_types.zig` (opcodes), `bytecode_generator.zig`, `bytecode_vm.zig`, and `bytecode_async.zig`.

**`compile()` chooses the backend, and the choice is a whitelist by exclusion.** `templateHasUnsupportedFeatures` (`src/compiler.zig:4249`) walks the AST and falls back to the AST interpreter if it finds `import`, `from_import`, `include`, `extends`, `filter_block`, a non-name `for` target, a `for ... if`, a `{% set %}` block-body, or a `set` to an attribute. The bytecode generator then drops its own program, by setting `BytecodeGenerator.unsupported`, for an expression the VM cannot run: a Python method call, a comparison chain, an unpacked argument, a tuple `set` target, a call with keyword arguments to anything but a macro the template defines (the VM's only keyword call is `CALL_MACRO`, which answers any other name with `""`), and a `{% call %}` block that passes keywords or whose callee is not a plain name (`CALL_MACRO_WITH_CALLER` carries neither). Anything else gets bytecode. Consequences that matter:

- **A new statement or expression form must be handled in both backends, or explicitly added to the fallback list.** Silently supporting it in only one means the template's behavior depends on whether some unrelated feature elsewhere in the file forced the AST path.
- **A built-in filter that takes parameters binds its keywords with `bindKeywords` (`src/filters.zig`)**, giving Jinja2's names and defaults in Jinja2's order, after any llama.cpp dispatch (under `llama_cpp_semantics` it binds nothing; `llamaArg` does that job). A filter without it ignores every keyword silently, which is how `truncate(length=5)` and `map(attribute='x')` came to do nothing.
- **The VM's fast filter opcodes (`fast_filter_opcodes` in `src/bytecode_generator.zig`) run only for a filter with no arguments, positional or keyword, and must give what the filter gives.** `FILTER_INT` calls `BuiltinFilters.int` for that reason: its own copy read `' 42 '` as 0 while the AST path read 42.
- `src/semantics.zig` exists precisely so the two cannot drift on operators: binary/unary/comparison semantics live there and both backends call in. Put shared expression behavior there, not in one backend.
- Async always uses the AST path — `renderAsync` ignores bytecode because the async executor is incomplete (`src/compiler.zig:335`).

**`RenderOptions` limits (`timeout_ms`, `max_depth`, `max_bytes`) are enforced by both backends, and only `renderWithOptions` installs them.** It copies the options into `ctx.render_options`, where both read them: the AST path checks `render_timer` and `Compiler.macro_depth` in `callMacro`; the VM calls `checkTimeout` from `executeRange` (one branch per instruction, a clock read every `timeout_stride`) and bounds `macro_frames` in its macro call. A new loop or call construct needs the same check in both, or a template escapes a limit by which backend it landed on. `max_bytes` puts `src/limited_allocator.zig` over the render arena; it counts growth and never refunds a free, so it bounds work as well as footprint. A refusal is recognised by `LimitedAllocator.exceeded`, not by the error that surfaced, because filters and globals remap `OutOfMemory` to `RuntimeError` on the way out — `overBudget` turns any failure after a refusal into `LimitExceeded`. The options stay on the `Context` afterwards, and the backends then disagree: a later plain `render` with that context gets the depth check on both, the timeout on the VM only (the AST timer is set by `renderWithOptions` alone), and the byte budget on neither.

Two public API surfaces, both used in-tree:

- `jinja.runtime.Runtime.renderString(source, vars, name)` — one call, does `fromString` → `compile` → `Context.init` → `render`. This is what the chat-template tests and the CLI use.
- The manual four-step flow in the README — `env.fromString`, `compiler.compile`, `context.Context.init`, `compiled.render` — when you need to reuse a compiled template or a context.

`src/environment.zig` is the hub: delimiters, whitespace control, autoescape, `undefined_behavior` (`strict` / `lenient` / `debug` / `chainable`), the filter and test registries, globals, the loader, and the template cache. `src/sandbox.zig` layers restricted attribute/callable/range access over it via `Environment.overlay()`.

**`src/tests.zig` is the Jinja `is` test registry** (`is defined`, `is number`, …), not the unit tests. Unit tests are `test/unit/`. Same for `src/errors.zig`, a legacy two-error holdover — the real error taxonomy is `src/exceptions.zig`.

### Performance machinery

These are load-bearing, not decoration; the README's speedup table depends on them and `bench-check` will notice if you remove one:

- `src/render_arena.zig` — a **thread-local arena backed by `std.heap.page_allocator`**, retained across renders (up to 1 MB). All intermediate render allocations go here and are bulk-reset. The steady-state render therefore makes *one* backing-allocator allocation: the returned string. Because it is page-backed it is invisible to `std.testing.allocator`'s leak check — that is deliberate, and it is why swapping in a caller allocator would undo the measured design.
- `src/loop_context.zig` — direct-field `loop` variable instead of a Dict, no per-iteration allocation.
- `src/value_pool.zig` (flyweights for `true`/`false`/`null`/small ints), `src/string_pool.zig` (interned literals), `src/buffered_output.zig`, `src/counting_allocator.zig` (allocation probes for the benchmarks), `src/diagnostics.zig` (phase timings, op counts).
- `src/aot_compiler.zig` generates Zig source from a template for build-time embedding — a separate path from both interpreters, benchmarked by `bench-aot`.

### Value ownership — the sharpest footgun

`Value.deinit` (`src/value.zig:663`) **frees `.string` unconditionally**. So a `Value` is either fully owned or fully borrowed, and the map you put it in has to know which:

- `.{ .string = "literal" }` and other borrowed values: put them in the vars map and call **only `vars.deinit()`**. This is what the README quickstart does.
- Values from `jinja.json_value.toValue`, from filters, or from `Dict.set`: owned. Iterate and `entry.value_ptr.deinit(allocator)` before `vars.deinit()`. This is what `src/chat_template_cli.zig` and the Qwen tests do.
- **Never mix the two in one map you tear down wholesale** — it either frees a string literal or leaks.

`Dict.set` dupes the key and takes ownership of the value, freeing any previous value at that key. `src/owned_registry.zig` is the same discipline for named registries (filters, tests, extensions): it reserves capacity *before* removing the old entry so a failed allocation cannot lose the previous value.

Otherwise the conventions are the ordinary ones: allocator first and stored as a field, the owner frees, `Environment` owns the loader after `setLoader` and owns cached templates from `getTemplate`/`fromString` (with the cache enabled — hence the `if (self.environment.template_cache == null)` guard in `renderString`).

## Adding tests

`build.zig` is ~800 lines of one repeated block per test root — `b.addModule` → `addImport("zigjinja", root_module)` → `b.addTest` → `b.addRunArtifact` → wire into steps. Follow the block above yours verbatim.

**Wire every new root into both its group step and `test_step`.** They are separate `dependOn` calls; a file registered only in the focused step silently never runs under `zig build test`. Symptom of a missed registration: your new test file never appears in `--summary all`.

Where things go: component behavior in `test/unit/`, whole render flows in `test/integration/`, source-to-output pairs as a `test.jinja` + `test.html` fixture directory driven by `evalFixture` in `src/root.zig`. Prefer `std.testing.allocator` unless the test is specifically about allocator behavior.

## Demos

Two front ends over one fixture, `fixtures/report.md.jinja` — a markdown environment report built from live process facts (login name, working directory, UTC clock, a bounded listing of the launch directory).

- `cli/` — `options.zig` parses the command line; `facts.zig` reads the process facts into an **owned** variable map; `report.zig` compiles and renders. It uses the **manual four-step flow** rather than `Runtime.renderString`, because only the long flow hands the `CompiledTemplate` back and `compiled.bytecode` is what says which backend ran.
- `web/` — a loopback HTTP server whose page posts a template plus a JSON context to `/api/render`. It reuses `cli/`'s facts through the barrel rather than a second copy.

Both directories follow ZIGSTYLE's `module.zig` barrel rule; `src/` keeps `root.zig`, which is the published module path.

**The demos are declared only for the root build (B.4.e).** `build()` calls `addFrontEnds` under `if (b.isRoot())`, and it builds its modules with `b.createModule`, not `b.addModule`. A package that depends on zigjinja for the library (llamazig) therefore neither compiles `cli/` and `web/` nor is handed a `zigjinja_demo` module. `addFrontEnds` wires `test:demo` and the demos' half of `test_step` itself, so a new demo test root goes there and not in `build()`.

**The server serves one request per connection with keep-alive off**, and that is load bearing, not a simplification: it accepts one connection at a time, and a browser opens several at once. Held open, the first connection starves the rest and the page hangs half-loaded — a sequential client like `curl` never sees it. The engine's render arena is thread-local, which is why the server stays single-connection rather than going concurrent.

Every failure the server answers has one shape, `{"ok":false,"error":"..."}`, written by `Reply.writeFailure` for both the handler's heap-built replies and `Server.fail`'s stack buffer, which is what still answers when the handler ran out of memory. A body over `body_max` is a `413`: refused before reading when `Content-Length` declares it (with the `Expect: 100-continue` cleared, since `respond` would otherwise invite the upload), and after reading when a chunked body runs over. The listing keeps the first `entry_max` names in byte order, not the first ones the filesystem returns.

The page's JSON field names are a contract it does not share a compiler with: `web/handler.zig` has a test asserting every reply field also appears in `web/index.html`, because a rename on the Zig side is otherwise silent until someone opens the page.

The fixture deliberately stays on the **bytecode path** — no `import`, `include`, `extends`, `filter_block`, non-name `for` target, `for ... if`, block-bodied `{% set %}`, or `set` to an attribute — so the reported backend means something. A test pins that.

## Chat templates

Real Hugging Face templates are the toughest compatibility target and drive most recent work (see `CHANGELOG.md` 1.3.x). `test/integration/templates/` holds them.

**Fixtures are byte-identical copies with recorded provenance.** `test/integration/templates/README.md` carries source URL, upstream commit, template version, SHA-256, and license for the Qwen community template, and the vendored `*.LICENSE.txt` sits beside it. The point is that the suite verifies the artifact users actually install — so do not reformat, prettify, or "fix" a template fixture. If a fixture is wrong, the engine is what changes.

The house pattern for a chat-template test: `@embedFile` the template, parse a JSON scenario into vars with `json_value.toValue`, set `undefined_behavior = .strict`, render through `Runtime.renderString`, and assert with `expectContainsAll` / `expectContainsNone` rather than on the full string. Strict undefined is the interesting part — it is what catches a variable the engine resolved by accident.

`zig-out/bin/zigjinja-render-chat-template` (`src/chat_template_cli.zig`) is the manual equivalent: JSON on stdin with a `template` key plus one key per variable, rendered output on stdout.

**llama.cpp's engine is the second reference, and llamazig's `make jinja-diff` is its gate.** It renders every template in llama.cpp's `models/templates/` (68) over seven conversations through this engine and through llama.cpp's `common/jinja`, compiled unmodified, and requires the text, which side raises, and the input marks to agree. Where llama.cpp departs from Jinja2, follow Jinja2 unless a shipped template depends on the difference, and say which in `CHANGELOG.md`.

**How a value prints depends on a thread-local, `value.string_style`.** Plain mode writes Python's `str()`, as Jinja2 does (`None`, `True`, `3.0`, `[1, 'a']`). `llama_cpp_semantics` keeps llama.cpp's form for output (none empty, booleans lower-case, `3`); its `~` and string filters go through `LlamaRepr` and are unaffected. `Value.toString` has no environment, so `CompiledTemplate.render`, `renderAsync` and `renderWithOptions` set the style from theirs (`enterStringStyle`) and restore it, and `Environment.parse` does the same around the optimizer, so a folded constant reads as the render would write it. A new render entry point, or anything else that stringifies values for a template at compile time, must do the same. Outside both, the style is `.python`.

**Input provenance rides on addresses, so copying a string drops its mark.** `src/provenance.zig` keeps a marked string's bytes in its own arena and looks the parts up by slice address; `Value.deepCopy` shares such a slice and `Value.deinit` leaves it alone, which is what lets a mark survive every variable read. Any operation that builds a new string is unmarked unless it calls `Provenance.mark`, `concat` or `basedOn` -- which is llama.cpp's default too, so an operation it propagates through and this engine does not shows up in `jinja-diff` as a trust difference, not silently. The marks reach rendered text only on the AST path (`visitOutput`); the VM writes none. So while a provenance or stats record is active, `CompiledTemplate.executableBytecode` returns null and `render`/`renderWithOptions` walk the AST even when bytecode exists. Otherwise marks would vanish and input would read as trusted template text. Keep any new render entry point behind it. llamazig binds through `jinja.provenance.active`, `.sentinels`, `.Part` and `.Provenance`, so those four stay at file scope even though everything else lives on the struct (`Provenance.activeOwns`, `Provenance.activePartsOf`); moving them breaks its `cli/chat.zig`.

**`Environment.llama_cpp_semantics` switches to llama.cpp's departures from Jinja2, and only the AST path honours all of it — so `compile()` never picks bytecode while it is set.** Off by default; llamazig turns it on and compiles with `use_bytecode = false`. The writers, equality and per-type builtin tables live in `src/llama_repr.zig` (`LlamaRepr`). The filter changes (`tojson`, `sort`, `indent`, `map`, `join`, `select`, `reject`, `selectattr`, `rejectattr`, `unique`, `items`, `string`) sit in `filters.zig` behind `BuiltinFilters.llamaMode(env)`, so the VM gets them too. The operator, name, subscript, loop, method and concatenation changes are `if (self.environment.llama_cpp_semantics)` branches in `compiler.zig`'s visitors, which the VM never reaches. That is a deliberate exception to the both-backends rule above, made safe by the fallback in `compile()` (pinned by a test in `test/unit/compiler.zig`). Every departure is pinned in `test/integration/llama_semantics.zig` (`test:llama`), whose expectations come from llama.cpp's source, not from this engine's output. A new departure gets a case there and a line under *llama.cpp departures* in `CHANGELOG.md`. A filter's string coercion applies only to a bare filter (`x | upper`), as in llama.cpp; with arguments the input goes through unchanged. Only an explicit `Compiler.compile(template, true)` or `compileWithBytecode` still reaches the VM with the flag on, and gets the filter half alone. Teach the VM the rest before removing the fallback. `namespace()` under the flag sets `Dict.shared`: `deepCopy` hands back the same mapping and `deinit` leaves it to the render's arena, which is how a macro's change to it stays visible to the caller. `llama_repr.recursive_limit` is llama.cpp's `JINJA_RECURSIVE_LIMIT` (128), and under the flag it bounds parsing, macro calls, list output and `tojson`. `Parser.enterDepth` stands where llama.cpp's `depth_guard`s do, so a new recursive parse path needs one.

**Usage statistics (`src/stats.zig`) are llama.cpp's capability probe, and they use the same address trick as provenance.** With a `Stats` installed as `stats.active`, the AST visitors record which bound values a render used and which operations it applied (`Stats.activeUsed`, `activeOp`, `activeUsedDeep`). `Value.deepCopy` calls `Stats.activeAlias` so a copy answers for its original. Addresses are the keys, so no address may be reused while the record lives. The plain render arena would break that, because it reclaims its newest allocation on free. So while stats are active, `CompiledTemplate.renderAllocator` swaps in `ScopedArena.retainingAllocator`, which never frees before `release`. Don't route render allocations around it. The bound values, and the `Context`'s copies of them, are the caller's to keep alive until the record is read. llamazig's `cli/common_chat/caps.zig` binds `jinja.stats.Stats` (`init`, `deinit`, `isUsed`, `hasOp`) and `jinja.stats.active`, so those stay where they are. The recording hooks propagate `OutOfMemory`; they are no-ops (one thread-local load) when nothing is active.
