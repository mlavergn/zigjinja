# Zig Jinja

Zig Jinja - A Jinja2 implementation in pure Zig

**A high-performance, Jinja2-compatible template engine for Zig.**

Zig Jinja implements the Jinja syntax and runtime features used by web templates, code generators, configuration tools, and Hugging Face chat templates. It is written in Zig 0.17.1, has no runtime dependencies beyond the Zig standard library, and exposes both AST and bytecode-backed rendering paths.

The project targets practical Jinja2 compatibility. Its unit and integration suites cover inheritance, includes, imports, macros, filters, tests, autoescaping, slicing, and production chat-template fixtures. Compatibility is not claimed for every Python/Jinja2 extension or edge case; consumers should test their own templates against both engines.

## Performance

On the checked-in render-only comparison suite, Zig Jinja is faster than Python Jinja2 in all four comparable scenarios:

| Benchmark | Python Jinja2 avg | Zig Jinja avg | Speedup |
| --- | ---: | ---: | ---: |
| Simple template | 3,450 ns | 877 ns | 3.93x |
| Loop template | 4,485 ns | 652 ns | 6.88x |
| Conditional | 3,414 ns | 139 ns | 24.56x |
| Filter chain | 4,006 ns | 222 ns | 18.05x |

Measured on 2026-07-14 on Apple Silicon with Zig 0.15.2 ReleaseFast, Python 3.13.3, and Jinja2 3.1.6. Templates are precompiled and only rendering is timed. Each steady-state Zig Jinja render made one backing-allocator allocation for the returned string.

Benchmark numbers are machine- and load-dependent. Regenerate the Python reference immediately before comparing:

```sh
# Use an installed Jinja2 package.
python3 test/benchmarks/benchmark_python.py

# Or, from this workspace, use the local reference checkout.
PYTHONPATH=../references/jinja/src python3 test/benchmarks/benchmark_python.py

zig build bench-compare -Doptimize=ReleaseFast
zig build bench-check -Doptimize=ReleaseFast
```

`bench-check` requires references for all four render scenarios and fails if Zig Jinja is not faster than Python by both average and median timing. The current reference metadata is stored in `test/benchmarks/python_reference.json`.

## Features

- Core statements: `for`, `if`/`elif`/`else`, `set`, `with`, `filter`, `include`, `import`, `from import`, `extends`, `block`, `macro`, and `call`
- Expressions: literals (lists, dicts, tuples), arithmetic, comparisons, boolean logic, tests, filters, attribute/item access, slices, calls, and inline conditionals
- Python's string, dict and list methods as chat templates call them: `strip`, `split`, `format`, `get`, `items`, `append`, `pop` and the rest of `src/methods.zig`
- `trim_blocks` and `lstrip_blocks`, and a local-time `strftime_now` resolved from `TZ` and the system zone database
- Opt-in input provenance (`src/provenance.zig`): which bytes of a render came from bound data, by llama.cpp's marking rules, so a chat prompt can be tokenized with control tokens honoured only in the template's own text
- Opt-in llama.cpp semantics (`Environment.llama_cpp_semantics`, `src/llama_repr.zig`): values written, compared, sorted and filtered as llama.cpp's chat-template engine does where it parts from Jinja2
- Opt-in usage statistics (`src/stats.zig`): which bound values a render used and which operations it applied, the probe llama.cpp uses to detect a chat template's capabilities
- Template behavior: inheritance, `super()`, includes, imported macro namespaces, autoescaping, configurable undefined behavior, and loaders
- More than 60 registered filters and aliases, plus more than 40 registered tests and aliases
- Hugging Face chat-template fixtures and regression coverage for production template patterns
- AST optimization, bytecode compilation, template caching, and reusable render arenas
- Custom filters, tests, extensions, globals, loaders, and sandbox helpers
- Async API foundation; Zig does not provide Python-style `async`/`await` semantics

## Requirements

- Zig 0.17.1 or later
- No runtime dependencies outside the Zig standard library
- Python 3 and Jinja2 only for the cross-language benchmark

## Installation

Add the package:

```sh
zig fetch --save git+https://github.com/mlavergn/zigjinja
```

Then import its module in `build.zig`:

```zig
const zigjinja = b.dependency("zigjinja", .{
    .target = target,
    .optimize = optimize,
});

exe.root_module.addImport("zigjinja", zigjinja.module("zigjinja"));
```

## Quick start

```zig
const std = @import("std");
const jinja = @import("zigjinja");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var env = jinja.Environment.init(allocator);
    defer env.deinit();

    const template = try env.fromString("Hello, {{ name }}!", "greeting");
    // With the default cache enabled, Environment owns the template.

    var vars = std.StringHashMap(jinja.Value).init(allocator);
    defer vars.deinit();
    try vars.put("name", .{ .string = "World" });

    var ctx = try jinja.context.Context.init(&env, vars, "greeting", allocator);
    defer ctx.deinit();

    var compiled = try jinja.compiler.compile(&env, template, "greeting", allocator);
    defer compiled.deinit();

    const output = try compiled.render(&ctx, allocator);
    defer allocator.free(output);

    std.debug.print("{s}\n", .{output});
}
```

## Common configuration

```zig
var env = jinja.Environment.init(allocator);
defer env.deinit();

env.autoescape = .{ .bool = true };
env.trim_blocks = true;
env.lstrip_blocks = true;
env.undefined_behavior = .strict;
```

`Environment` also supports custom delimiters, line-statement prefixes, newline handling, cache sizing, auto-reload, sandbox mode, and async mode.

To render a template whose author you don't trust to keep it small, bound the render with `renderWithOptions`. Each limit is off when null:

```zig
const output = try compiled.renderWithOptions(&ctx, allocator, .{
    .timeout_ms = 1000, // past it: error.TimeoutError
    .max_depth = 64, // macro calls nested past it: error.LimitExceeded
    .max_bytes = 16 * 1024 * 1024, // allocated past it: error.LimitExceeded
});
defer allocator.free(output);
```

`max_bytes` counts every byte the render allocates for intermediate values, without refunding frees, so it bounds the work done as well as the memory held. Both execution backends apply all three limits.

`env.llama_cpp_semantics = true` renders as llama.cpp's chat-template engine does. It is off by default. When it is on:

- a list, mapping, none or boolean concatenated to a string, given to a string filter, or passed to `string` reads as Python writes it (`{'k': 'v'}`, `None`, `True`)
- `tojson` keeps a mapping's insertion order and takes Hugging Face's arguments
- `sort`, `indent`, `map`, `join`, `select`, `reject`, `selectattr`, `rejectattr` and `unique` follow llama.cpp
- `==` uses llama.cpp's equivalence rules; arithmetic is computed in doubles (an integer result saturates), `//` floors, `%` takes the divisor's sign as Python's does, strings order by bytes, and comparing other mixed types is an error
- `sum`, `dictsort` and `divisibleby` follow llama.cpp, and a `caller` can be kept and called after its block
- `strip`, `trim`, `lstrip` and `rstrip` strip Unicode whitespace or the code points of `chars`, and `replace` with a count of 0 replaces nothing
- a string iterates in `for` as its bytes
- a filter or method the value's type lacks is an error; one it has, read as a member (`'abc'.upper`), is a function, as is a macro read as a variable, which can then be called
- `namespace()` is one shared object, not a copy
- a template, macro call chain or output value nested deeper than llama.cpp's limit of 128 levels is an error

While the flag is on, `compile()` and `Runtime.renderString` always use the AST interpreter. The bytecode VM applies only the filter changes, so don't request bytecode explicitly with the flag on. To pin the clock `strftime_now` reads, for example when diffing renders against another engine, set `jinja.time.fixed_timestamp`.

## Loaders

The package provides filesystem, dictionary, function, package, prefix, choice, and module loaders. Configure a loader on the environment before calling `getTemplate`:

```zig
var loader = try jinja.loaders.FileSystemLoader.init(
    allocator,
    &[_][]const u8{"templates"},
);

// Environment takes ownership of the loader interface.
env.setLoader(loader.getLoader());
const template = try env.getTemplate("index.jinja");
```

The environment owns the loader after `setLoader` and owns cached templates returned by `getTemplate` or `fromString`. Refer to the source documentation when disabling the template cache or using loader interfaces directly.

## Custom filters and tests

Filters receive the allocator, input value, positional and keyword arguments, and optional context/environment handles:

```zig
fn shout(
    allocator: std.mem.Allocator,
    value: jinja.Value,
    args: []jinja.Value,
    kwargs: *const std.StringHashMap(jinja.Value),
    ctx: ?*anyopaque,
    env_handle: ?*anyopaque,
) jinja.filters.FilterError!jinja.Value {
    _ = args;
    _ = kwargs;
    _ = ctx;
    _ = env_handle;

    const text = try value.toString(allocator);
    defer allocator.free(text);

    const result = try allocator.dupe(u8, text);
    for (result) |*byte| byte.* = std.ascii.toUpper(byte.*);
    return .{ .string = result };
}

try env.addFilter("shout", shout);
```

The public callback contracts are `jinja.filters.FilterFn` and `jinja.tests.TestFn`.

## Demos

Two front ends over one fixture, `fixtures/report.md.jinja` — a markdown
environment report rendered from live process facts: your login name, the working
directory, the UTC clock, and a bounded listing of the directory the demo was
launched from.

```sh
# Render the report once, to standard output.
zig build run-demo

# Print the JSON context instead of rendering it.
zig build run-demo -- --context

# Render a different template, or write the result to a file.
zig build run-demo -- --template path/to/other.jinja --out report.md

# Serve the playground: edit the template and the context side by side,
# re-render on demand, preview the markdown.
zig build demo
```

`zig build cli-demo` and `zig build web` build the two executables without
running them. A debug build, which is the default, traces each entry point
(`main`, and the server's startup and shutdown) to standard error, never once
per request. Standard output stays clean, so redirecting the report still captures
only the markdown. Add `-Doptimize=fast` to silence the trace. The demos are
declared only when zigjinja is the root build, so a project that depends on
it for the library never builds them.

Both report **which backend executed the render**. `compile` picks bytecode
unless the template uses a form on the fallback list, and nothing else in the
repository makes that choice visible to a human — in the playground, adding a
`{% filter upper %}` block flips the badge from `bytecode VM` to
`AST interpreter` as you type. The playground also exposes `undefined_behavior`,
so the difference between `strict` and `lenient` on a misspelled variable is one
dropdown away.

The web demo serves on loopback at a random port and opens a browser:

| Variable | Effect |
| --- | --- |
| `ZIGJINJA_WEB_PORT` | Bind this port instead of a random one |
| `ZIGJINJA_WEB_OPEN=0` | Do not launch a browser |

It is a demo, not a server: one connection at a time, no TLS, no authentication.
The markdown preview uses [marked](https://github.com/markedjs/marked), vendored
under `web/vendor/` and served from the binary so the demo needs no network at
all — see [web/vendor/README.md](web/vendor/README.md) for provenance.

## Build, test, and benchmark

```sh
# Build the package.
zig build

# Run the complete registered test graph.
zig build test

# Run only unit or integration tests.
zig build test:unit
zig build test:integration

# Run the general, diagnostic, and AOT benchmark suites.
zig build benchmark -Doptimize=ReleaseFast
zig build bench-diagnostic -Doptimize=ReleaseFast
zig build bench-aot -Doptimize=ReleaseFast
```

Formatting and linting run through `make`, and both fail on findings:

```sh
make format        # zig fmt build.zig, src, cli, web, test
make format-check  # report what format would change, without writing
make lint          # zlint against ../styleguide
make validate      # clean -> format -> lint -> build -> test -> bench -> demos
make doc           # API documentation into zig-out/docs
```

See [test/README.md](test/README.md) for the complete test-step list, benchmark methodology, and reference setup.

## Compatibility notes

- Values print as Jinja2 prints them, with Python's `str()`: `{{ none }}` is `None`, `{{ true }}` is `True`, `{{ 3.0 }}` is `3.0`, and a list or mapping writes its strings quoted (`[1, 'a', None]`). With `llama_cpp_semantics` set, output keeps llama.cpp's form instead: none empty, booleans lower-case. `Value.toString` called outside a render writes Python's form; `jinja.value.string_style` selects the other.
- `compile` selects bytecode when the template uses supported statements and falls back to AST execution for unsupported bytecode features.
- Imports, includes, inheritance, filter blocks, dict literals, method calls, and some complex assignments currently use the AST path.
- Chat templates render as llama.cpp's own engine renders them: all 68 templates in its `models/templates/`, over a fixed set of conversations, agree in text, errors and input marking (llamazig's `make jinja-diff`). Where llama.cpp departs from Jinja2 the engine follows Jinja2 unless a shipped template depends on the difference: `default` treats none as missing, as llama.cpp does, while `split()` with no separator splits on whitespace runs, as Python does.
- Usage statistics and input provenance are written only by the AST interpreter. While either record is active, `render` uses it even for a template compiled to bytecode, and `compile()` always picks it when `llama_cpp_semantics` is set.
- Sandboxing and async APIs exist, but applications should validate their own security and concurrency requirements. The sandbox restricts what a template can reach, not how long it runs; pair it with `renderWithOptions` limits for untrusted templates.
- The production chat-template suite is representative, not an exhaustive proof of compatibility with every tokenizer template.

## License

MIT. See [LICENSE](LICENSE).

## Acknowledgments

Zig Jinja is inspired by [Jinja2](https://github.com/pallets/jinja), maintained by the Pallets project.
