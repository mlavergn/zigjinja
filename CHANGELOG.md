# Changelog

All notable changes to Zig Jinja are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

Chat templates render as llama.cpp's own engine (`common/jinja`) renders
them: all 68 of its model templates, over seven conversations, agree in text,
in which side raises, and in which bytes are marked as input. Measured by
llamazig's `make jinja-diff`, which started at 26 of 68.

### Added

- **llama.cpp v1.1.1's engine** (common/jinja @1579b0254), under `llama_cpp_semantics`: `%` takes the divisor's sign as Python's does, an integer pair exactly (`-7 % 3` is `2`, `x % 0` raises, `x % -1` is `0`) and any other pair a float (`6.0 % -2` is `-0.0`); `strip`/`trim`/`lstrip`/`rstrip` strip Python's Unicode whitespace (U+3000, U+00A0, U+2028...) and whole code points of `chars`, take `chars=none`, and every one checks its arguments as `strip` does; `replace` with a count of 0 replaces nothing, and a positive count raises on any string, not only on input (an unmarked string went to zigjinja's filter, which honours it); a string iterates in `for` as its bytes, each unmarked; a missing member that names one of the value's builtins (`p['items']` on a mapping without `items`, `'abc'.upper`) and a macro named as a variable are functions, defined and truthy under every undefined behavior, a macro kept in a variable calls it, and a function has no attributes. Input marks are a bit field there now, of which llama.cpp's chat code sets only the input bit, so a part here stays input or not; the one visible change is that a string of no parts (`'  '|trim`, an empty `set` block) is no longer all input, so what is built from it (`replace`, a slice, `format`, the TTS norm builtins) is template text.
- **llama.cpp v1.1.0's engine** (common/jinja @171527522), under `llama_cpp_semantics`: `tojson(sort_keys=true)` sorts every mapping's keys in byte order (Thinking Machines' Inkling templates use it); `sum` takes `attribute` and `start`; `//` floors; strings compare with `<`, `>`, `<=`, `>=` in byte order; a sign is unary wherever an operand starts (`x if c else -1`, `not -1`), each one a level of the parser's depth guard; `divisibleby(0)` raises; a float becomes an integer saturating, NaN as 0; a `caller` can be kept and called after its block. See *llama.cpp departures*. Scopes already looked names up through their parents, so v1.1.0's scope change needed nothing here.
- **Integer mapping keys**: under `llama_cpp_semantics` a key written as an integer (`{0: 'a'}`) is remembered as one (`Dict.int_keys`), so iterating, `items`, `keys`, `list` and `dictsort` give the integer back and `string` writes it unquoted. ByteDance Seed-OSS compares such keys with an integer budget.
- **Callable variables, tuple `set` targets, `append` returning its list**, as llama.cpp v1.0.0's `chat-tts-norm.cpp` needs them: a native callable bound as a variable is called like any function; `{% set a, b = expr %}` unpacks a list, its length checked and an invalid target raised at run time (runtime.cpp's `set_statement`); under `llama_cpp_semantics` `list.append` returns the list (value.cpp:1242).
- **Comparison chains and argument unpacking**, as llama.cpp v1.0.0 has them (cd2db800d): `a < b <= c` is `a < b and b <= c` with each operand evaluated once (a single comparison stays a `BinExpr`, in both modes, as Jinja2 chains too); `*list` and `**dict` unpack call, filter and test arguments, anywhere in the list; a macro's or a caller's parameters refuse them. Under `llama_cpp_semantics` `**` is no power operator, as llama.cpp has none.
- **Dict and tuple literals**: `{'a': 1}`, `{}`, `(a, b)`, `(a,)`, with a `}}` inside `{{ }}` closing a dict rather than the tag.
- **Input provenance**, opt-in (`src/provenance.zig`): with a `Provenance` record active, every bound string can be marked as input and the marks follow llama.cpp's rules through concatenation, case changes, `strip`, `split`, `replace`, `format`, macros and `set` blocks. Rendered output carries the input runs between sentinel bytes; `Provenance.decode` turns them back into parts. A *token* kind lets a caller tell its own BOS/EOS spellings apart from message text that happens to spell them.
- **Python methods** (`src/methods.zig`): `upper`, `lower`, `title`, `capitalize`, `strip`/`lstrip`/`rstrip` with `chars`, `startswith`/`endswith` with bounds, `split`/`rsplit` with `maxsplit`, `replace`, `format`, `indent`; dict `get`, `keys`, `values`, `items`; list `append` and `pop`, which change the stored list.
- **`trim_blocks` and `lstrip_blocks`** are implemented; they were configuration fields the lexer never read.
- **`strftime_now` formats local time** (`src/localtime.zig`): `TZ` (a TZif path, a zone name or a POSIX rule) when the environment is reachable through libc, else `/etc/localtime`, with the TZif footer's POSIX rule evaluated past the last listed transition; `GetTimeZoneInformation` on Windows. It formatted UTC.
- `Environment.last_syntax_error_line`, the line a failed parse stopped at.
- **llama.cpp semantics**, opt-in (`Environment.llama_cpp_semantics`, `src/llama_repr.zig`): where llama.cpp's engine departs from Jinja2, render as it does. See *llama.cpp departures* below. `compile()` takes the AST path whenever the flag is set, because the bytecode VM applies only the filter half.
- **Usage statistics**, opt-in (`src/stats.zig`): with a `Stats` record active, the AST path records which bound values a render used and which operations it applied, keyed by address as provenance is. This is llama.cpp's capability probe (`common/jinja/caps.cpp`). While a record is active, renders allocate through a retaining arena (`ScopedArena.retainingAllocator`), so a freed copy's address cannot be reused and credited to the wrong value.
- `time.fixed_timestamp` pins the wall clock `strftime_now` reads, so a harness can compare two engines' renders.

### Changed

Breaking, hence 4.0.0: output of templates rendered without `llama_cpp_semantics` changes where it differed from Jinja2's. The entries under *Fixed* for `map`, `format`, `round`, `reverse`, `sort`, `unique`, `truncate`, `center` and `indent` change output too.

- **Values print as Jinja2 prints them**, with Python's `str()`: `{{ none }}` writes `None` where it wrote nothing, `{{ true }}` writes `True` where it wrote `true`, a whole float keeps its fraction (`3.0`, `1e+16`), and a list or mapping writes its items as Python's `repr()` does (`[1, 'a', None]`, `{'k': "it's"}` where it wrote `[1, a, ]` and `{"k": it's}`). The same holds for `~`, `join`, `string` and every other place a value becomes text, on both backends, in constants the optimizer folds, and in AOT-compiled templates. Under `llama_cpp_semantics` output keeps llama.cpp's form, none empty and booleans lower-case. The choice is a thread-local, `value.string_style` (`StringStyle.python` or `.llamaCpp`), which every render sets from its environment and restores; `Value.toString` called outside a render writes Python's form.

### Fixed

- **`dict()` and `namespace()` read only a lone mapping**, in every mode: `dict(d, k=v)`, `dict([['k', v]])` and `namespace(d, k=v)` gave an empty mapping or namespace. They take a mapping or a list of pairs before their keywords, as Python's `dict` and llama.cpp's `toobject` (value.cpp:380 @1579b0254) do -- OVHaiLLM Olala's template writes `dict(tool_metadata, id=...)` -- and raise on anything else.
- **A global or filter called with keyword arguments rendered `""` on the bytecode path**: `{% set ns = namespace(a=1) %}{{ ns.a }}`, `lipsum(n=1)`, `{{ dict(a=1) }}`. The VM's only call that carries keywords is a macro call, which answers any other name with `""`; a template that calls anything else with keywords now renders on the AST path, and a macro called with keywords keeps bytecode. A namespace written with `{% set ns.x = ... %}` was unaffected, since that already forced the AST path.
- **Built-in filters ignored keyword arguments**, on both backends: `truncate(length=5)`, `round(precision=2)`, `join(d='-')`, `center(width=5)`, `sort(reverse=true)`, `map(attribute='name')` -- which returned its input unchanged -- and the rest rendered as if the keyword were absent. A filter's Jinja2 parameters are now bound by name as Python binds them, a skipped one taking Jinja2's default; one given both by position and by keyword, or a required one skipped, raises. Under `llama_cpp_semantics` the filters bind llama.cpp's way, as before.
- **Unary minus truncated a float**: `{{ -2.5 }}` was `-2`, `-x` of `2.5` was `-2` and `-0.5 * 2` was `0`, because the VM and the optimizer each negated `toInteger()` first. Unary minus now lives in `semantics.negate`, which all three paths call: a float keeps its fraction, a boolean negates as the integer it is, and anything else -- a numeric string included -- raises, as Python's `-` does. The optimizer no longer returns a unary operand it has just freed (`+'x'`).
- **`reverse` reversed a list's printed text**: `[1, 2] | reverse | join(',')` was `]2 ,1[`, and `for x in l | reverse` looped over characters. It reverses a list's items, a string's code points rather than its bytes, and a mapping's keys; undefined gives an empty list, and anything else raises.
- **`min` and `max` returned an item of a list the caller then freed** -- a use-after-free, a panic in a safe build -- for any item that was not a number, and compared only numbers: `['b', 'a'] | max` was empty. They return a copy, take `case_sensitive` and `attribute`, and order as `sort` does. **`sort` compared numbers as text** (`[10, 9, 100]` sorted `10, 100, 9`); numbers now compare as numbers, strings by their bytes without regard to ASCII case unless `case_sensitive`, lists item by item, and a pair Python cannot order (`1` and `'a'`, two mappings) raises. Under `llama_cpp_semantics`, `min` and `max` follow llama.cpp's (value.cpp:1312), with `attribute`.
- **`select` and `reject` ignored their test**: `select('odd')` kept every truthy item. They run the named test, the environment's own included. **`map('name')` took an attribute called `name`**; as in Jinja2 it applies the filter `name` to each item with the remaining arguments (`map('upper')`, `map('replace', 'a', 'o')`), and only `map(attribute='name')` takes attributes. A template that wrote `map('field')` for an attribute must write `map(attribute='field')`; `fixtures/report.md.jinja` did, and now does not.
- **`format` filled `{}` placeholders**; Jinja2's `format` is Python's `%` operator, so `'%s-%s' | format(1, 2)` is `1-2`, with flags, width, precision, `%(name)s` and the `s r d i u f F e E g G x X o c` conversions, and an argument count that does not match raises. Under `llama_cpp_semantics` it keeps llama.cpp's `{}` placeholders. A tie in `%f` rounds away from zero where Python rounds it to even (`'%.1f' % 2.25`).
- **`unique` was case-sensitive and took no `attribute`**; as in Jinja2 it ignores ASCII case by default and compares by an `attribute` path when given one.
- **`int` and `float` ignored `default`, and `int` its `base`**: `'abc' | int(default=7)` was 0. A string is read as Python's `int(s, base)` reads it, prefixes included, or else as a float and truncated, and anything else gives `default`; `float` gives `default` for what Python's `float()` rejects. The VM's fast `| int` parsed strings its own way (`' 42 '` was 0) and ran even with keyword arguments; it now calls the filter, and only without arguments.
- **`round` returned an integer**; as in Jinja2 it returns a float (an integer input rounded `common` stays one), rounds an exact tie to even (`2.5` is `2.0`), and takes `method`: `common`, `ceil` or `floor`.
- **`indent` took its width as a prefix string**: `indent(2)` prefixed `2`. A number is now that many spaces, a blank line is left unindented unless `blank`, and `first` indents the first line, as in Jinja2. `map` takes `default` for an item without the attribute, `dictsort` takes `reverse`, and `truncate` and `center` default to Jinja2's 255 and 80 rather than the input's length.
- **`center` leaked its fill string and indexed an empty one**; an empty fill raises, as Python's does.
- **A filter called as a function got `""` as its input on the AST path** (`truncate(s, 5)`), while the VM passed the first argument; both now pass the first argument.
- **A `{% call %}` block dropped its keyword arguments on the bytecode path** (`{% call m(1, y=2) %}` ran as `m(1)`), and one whose callee was not a plain name rendered nothing there. Both now render on the AST path.
- **Failed allocations freed memory twice or leaked**: `dict()`, `namespace()`, `cycler()`, `joiner()` and `Namespace.toDict` freed their dict twice, and leaked a value whose binding failed; `Value.deepCopy` of a list or mapping leaked what it had copied so far. Each is now checked at every allocation by `std.testing.checkAllAllocationFailures`.
- **An empty `{% else %}` or `{% elif %}` branch swallowed the rest of the template**: the parser read the following `{% endif %}` as the branch's first statement and kept going to EOF, silently.
- **A statement inside a `{% set %}`, `{% filter %}`, `{% with %}` or `{% autoescape %}` block was emitted as text**: looking for the end tag consumed the inner tag's `{%`.
- **The optimizer folded `{% if false %}...{% elif ... %}` to its `else`**, skipping the `elif`s.
- **`and` and `or` returned booleans**; they return an operand, as in Jinja2, so `message.get('name') or message['role']` is a string. Both execution backends.
- **`default` replaced every falsy value**, `true` included; it replaces undefined and none, or any falsy value with `boolean=true`. Both backends.
- **`selectattr`/`rejectattr` ignored their test**, so `selectattr('role', 'equalto', 'system')` selected every item with a role.
- **`dictsort` returned `{key, value}` dicts** rather than pairs, so `for k, v in d | dictsort` did not unpack.
- Dicts iterate in insertion order (`StringArrayHashMapUnmanaged`), as Python's do.
- An attribute of a string, number or list is undefined rather than an `AttributeError`, as in Jinja2: `content[0].type` on string content.
- Statement keywords (`call`, `block`, `set`, ...) are names outside the statement position: `{% for call in calls %}`.
- `x if cond` without `else` is undefined when false; `True`/`False` are literals; `-#}` trims after a comment.
- `select`, `reject`, `selectattr`, `rejectattr` and `map` give `[]` for none and undefined, as llama.cpp's do.
- **`loop.previtem` and `loop.nextitem` were the loop's own items, handed to a caller that frees what it gets**, on the AST path. They are now copies.
- **Adjacent string literals are one string**, as in Python, Jinja2 and llama.cpp: `'a' 'b'` is `'ab'`. They were a syntax error (Google's TranslateGemma template writes them).

- **A keyword was no attribute name**: `a.else`, `a.if`, `a.true` and `{% set ns.else = 1 %}` failed to parse; after a dot any word is a name, as in Jinja2 and llama.cpp.
- **Converting a NaN, infinite or out-of-range float to an integer was illegal behaviour** (`int`, `round`, `range`, `Value.toInteger`); it saturates, NaN as 0 (`value.floatToInt`, llama.cpp's `float_to_int`).
- **`x is divisibleby -1` overflowed** for the most negative integer.
- **`sum` truncated a float item and took no arguments**; it adds floats as floats and takes Jinja2's `attribute` (a dotted path) and `start`.
- **A slice of an input string lost its input mark** under provenance; it keeps it, as llama.cpp's string `slice` does (`mark_input_based_on`).
- **The web demo dropped the connection on a body over 4 MB** instead of answering; it answers `413` with the usual `{"ok":false,"error":...}`, before reading when `Content-Length` declares the size and without inviting the upload with `100 Continue`.
- **The web demo's own error answers did not escape their reason**; every failure is now written by one JSON writer, `Reply.writeFailure`.
- **The demos' directory listing kept the first 64 entries the filesystem returned**, not the first 64 by name, so a large directory reported a different 64 per filesystem. Running out of memory while listing is now an error rather than an empty listing.
- **The demos traced every function entry**, about 80 lines of standard error per report in a debug build; they trace only `main` and the server's startup and shutdown (ZIGSTYLE D.3.a). They are declared only for the root build, so a project depending on zigjinja for the library no longer compiles them or receives a `zigjinja_demo` module (ZIGSTYLE B.4.e).

### llama.cpp departures

All of these apply only with `llama_cpp_semantics` set. The defaults stay Jinja2's. Each follows `common/jinja/runtime.cpp` and `value.cpp`, and each is pinned by `test/integration/llama_semantics.zig` (`zig build test:llama`).

- **Writing values**: a list, mapping, none or boolean joined to a string with `+` or `~`, given to `string`, or given to a string filter (`capitalize`, `lower`, `replace`, `strip`/`trim`, `title`, `upper`, `wordcount`) reads as Python writes it: `{'k': 'v'}`, `None`, `True`. Since llama.cpp v0.9.0 (`apply_filter_by_name`) a filter given arguments is coerced too: `5 | replace('5', '6')` is `6`.
- **`tojson`** keeps a mapping's insertion order, takes Hugging Face's `ensure_ascii`, `indent`, `separators` and `sort_keys` (since llama.cpp v1.1.0: every mapping's keys in UTF-8 byte order, a float key as written), and writes a float as Python's `json.dumps` does (llama.cpp v0.7.0's `float_json`): the shortest digits that read back, fixed for 1e-4 <= |x| < 1e16 and `1e+16` past it, `NaN`, `Infinity` and `-Infinity`. A float mapping key (`{0.5: 'a'}`) is remembered as one (`Dict.float_keys`) and written the same way.
- **Floats** (llama.cpp v0.7.0): `string` and `safe` write Python's `str()` (`0.30000000000000004`, `1e-05`, `nan`); a float written bare or joined to a string stays `std::to_string` with its trailing zeros trimmed, now computed from the exact value as C's `%f` does (`1e23` is `99999999999999991611392.0`; Zig's `{d:.6}` rounded the shortest digits instead).
- **Empty parts** (llama.cpp v0.7.0's `common_chat_prompt` shows them): an empty string output where llama.cpp keeps it as a part of its own -- an empty input string between template text, an empty template string (a `bos_token` of `""`) before input -- survives rendering: an empty input run goes out between the sentinels and an empty template run as the new `provenance.empty_template` byte, and `decode` gives both back as parts, merging one into a neighbour of its kind as `gather_string_parts` does. Empty rendered text decodes to a string of no parts, which outputs nothing.
- **`safe`** gives a string back, as each type's builtin in llama.cpp does: a string itself, so its input marks travel through `"Use '"|safe + name` (functionary v3.1, Ministral 3, Devstral; the copy into a markup dropped them); none, a boolean and a float as their `string`, an integer as JSON, an undefined as `""`.
- **Loop scope** (llama.cpp v0.7.0): each iteration of a `for` runs in its own scope, so a `set` in the body reaches neither the next iteration nor the code after the loop; a namespace is shared, and an `else` block runs in the enclosing scope.
- **`sort`** compares numbers as numbers and anything with a string as strings, always case-sensitive, and keeps equal items in order. **`indent`** takes llama.cpp's `width`/`first`/`blank`. **`map`** takes `attribute=` with `default`, or (llama.cpp v0.9.0) a filter name and that filter's arguments, applied to each item as `x | name(...)` would be: `map('upper')`, `map('replace', 'a', 'o')`, `map('join', d='-')`. **`items`** of none or undefined is `[]`.
- **`==` and `!=`** are llama.cpp's equivalence: numbers by integer and double, and lists or mappings element by element, except that one holding a container equals nothing.
- **Strictness**: an undefined or none operand raises unless it is joined to a string. The exceptions are `x in undefined`, which is false, and `none in x`, which is looked up like any value. `~` raises unless one side of its first pair is a string. Only a list, a mapping or (since v1.1.1) a string iterates, a string as its bytes, and undefined iterates as empty. A subscript needs a list, mapping or string. A filter or method the value's type lacks (each type's `get_builtins()`) raises. An unknown name stays undefined rather than lenient's `""`.
- **Builtin arguments** (llama.cpp v0.9.0): `upper`, `lower`, `title` and `capitalize` take no argument, `strip`/`trim` (and since v1.1.1 `lstrip` and `rstrip`) only `chars`, none or a string (and then strips those code points, filter or method), `join` only `d` and `attribute`, on a string, a list or an undefined, however they are reached -- filter, method, `{% filter %}` or `map`; anything more raises, every argument counted against the maximum, keyword or not.
- **`namespace()`** is one shared object, so a macro's change to it is visible to its caller.
- **Tests** (llama.cpp v0.6.0): a test takes one argument without parentheses when a literal, a list, a dict or a name follows it (`x is divisibleby 3`); `iterable` and `sequence` hold for a mapping, a list, a string and undefined; `sameas` answers by value for none, booleans and integers from -5 to 256, by identity for a list or mapping (approximated by equality, a variable being a copy), and never for a string, a float or an undefined operand.

- **Arithmetic** (llama.cpp v1.1.0, runtime.cpp:183): two numbers -- integers or floats, never booleans -- are computed in doubles, an integer read as its double or, when that does not truncate back to it (2^53 + 1), as an infinity of its sign; `+`, `-` and `*` give an integer back unless an operand is a float, saturating (`9223372036854775807 + 1` stays there); `/` is always a float and dividing by zero gives an infinity or NaN; `//` floors, an integer pair exactly, raising on a zero divisor and wrapping the most negative integer divided by -1; `%` is Python's since v1.1.1 (runtime.cpp:218): the result takes the divisor's sign, an integer pair exactly and raising on a zero divisor, any other pair a float, a zero signed as the divisor. A string times an integer repeats it, input marks kept. Anything else between other types -- `true + 1`, `[1] + 1`, `{} + {}` -- raises.
- **Ordering** (v1.1.0): `<`, `>`, `<=` and `>=` order two numbers as doubles and two strings by their UTF-8 bytes; any other pair raises (`'a' < 1`, `[1] < [2]`).
- **Numbers and signs** (v1.1.0): a number literal is digits with an optional fraction, no exponent (`1e5` is `1` then the name `e5`); a `+` or `-` where an operand is expected is unary, each a level of the depth guard (`-` x127 before `1` is too deep); a test binds tighter than `*` and looser than a filter, so `-x|abs is number` tests `(-x)|abs`, and `x is divisibleby -1` is `(x is divisibleby) - 1`, whose test then lacks its argument; `~` is never unary, and `{{ }}` is an error.
- **`sum`** (v1.1.0): the items, or their `attribute` (a key, or a list index, digits included), added to `start` in doubles; an integer result unless `start` or an item is a float; an item that is not an integer or a float, or lacks the attribute, raises; an undefined input sums to 0.
- **`divisibleby`** (v1.1.0): both integers, a zero divisor raises, also through `select`/`reject`.
- **`dictsort`**: numbers as numbers, a string against a number or a string as strings, always case-sensitive, `reverse` descending (value.cpp's `value_compare`).
- **`caller`** (v1.1.0's `call_statement` snapshot): a function that can be kept in a variable, a mapping or a namespace and called after its block ended, giving the block's text. zigjinja still renders the block once, when the call starts.
- **A call to nothing** evaluates its arguments before raising, as llama.cpp evaluates them before the callee, so its capability probe sees them used (n4ze3m's tiny-voca TTS template).

### Compatibility

- Method calls and dict literals run on the AST path; a template using them no longer compiles to bytecode.
- `''|default('x')` is now `''`, as in Jinja2; use `default('x', true)` for the old behaviour. Two tests were updated accordingly.
- `Value.deepCopy` returns `std.mem.Allocator.Error!Value` rather than an inferred error set.

## [2.0.2] - 2026-09-30

One addition. No behaviour changes to parsing, compilation or rendering.

### Added

- **`meta.findUndeclaredVariables`** — the variables a parsed template reads but never binds, in first-appearance order and without duplicates. The Zig answer to Python's `jinja2.meta.find_undeclared_variables`, and the piece a caller needs to build a form for a template without rendering it first. `src/meta.zig` walks the AST rather than the source, so it is right where a lexical scan is not: a `{% for item in items %}` body asks for `items` and not `item`, and `{% set %}`, `{% with %}`, macro parameters and imported names are all recognised as the template's own. A filter or test name is not reported — those resolve in the environment's registries, never in the context — while their arguments are. Frees the list with `meta.freeVariables`; the names inside it belong to the template.

## [2.0.1] - 2026-09-13

Three engine fixes, each with a regression test. No API changes.

### Fixed

- **A filter returning its input unchanged was a use-after-free.** The bytecode VM frees a filter's input and then the result it pushed, so a pass-through arm handed back memory about to be freed twice — `{{ x | list }}` segfaulted and `{{ x | list | length }}` panicked with a garbage length. All 15 pass-through returns in `src/filters.zig` now copy; `abs`, `sum`, and `random` take the allocator they previously discarded.
- **A newline inside a `{% %}` or `{{ }}` tag silently truncated the template.** It lexed as `DATA`, which ended the tag's token run: text before the tag rendered, everything after it was dropped, and the parse still succeeded. Newlines inside a tag are now whitespace, as Jinja2 allows, so multi-line conditions and multi-line list literals work.
- **A syntax error is now reported instead of silently swallowed.** The parser recovers past a bad tag so it can scan the whole template, but the first error is re-raised when parsing finishes rather than discarded — a malformed tag previously produced a *successful* parse of whatever preceded it.
- **An unknown tag inside a loop body consumed the token after it**, swallowing the loop's content and running the body parse to EOF. `parseBodyUntil` now advances only when the statement parse consumed nothing.

### Compatibility

- An **unknown tag stays skipped** rather than raising, and its body still renders. Jinja2 raises here; llama.cpp's minja does not, and real model chat templates carry tags this engine does not implement — `{% generation %}`, HuggingFace's assistant-token masking marker, is the common one. Failing a whole template over an annotation would make the engine unusable for the GGUF templates it exists to render. A stray end tag stays tolerated for the same reason.
- All 18 chat-template fixtures in `test/integration/templates/` render byte-identically to 2.0.0.

## [2.0.0] - 2026-09-13

Renamed from Vibe Jinja, with breaking changes to the module name, several
public functions, and the handling of malformed templates.

### Added

- **CLI and web demos.** `zig build run-demo` renders `fixtures/report.md.jinja` — a markdown environment report — from live process facts: the login name from the environment, the working directory, the UTC clock, and a bounded listing of the launch directory. `zig build demo` serves the same fixture as an editable playground on loopback, with the template and its JSON context side by side and a markdown preview.
- Both demos report **which execution backend ran**, read from `CompiledTemplate.bytecode`. The playground makes the compiler's fallback visible live: adding a `{% filter upper %}` block flips the badge from `bytecode VM` to `AST interpreter`. It also exposes `undefined_behavior`, so the difference between `strict` and `lenient` on a misspelled variable is one control away.
- `cli/` and `web/` join `src` in `build.zig.zon`'s `paths`, and new build steps `cli-demo`, `run-demo`, `web`, `demo`, and `test:demo`. `make demo` and `make demo-cli` wrap the two; `make validate` now also renders the report and builds the web demo.
- The web demo serves one request per connection with keep-alive off. It accepts one connection at a time, and a browser opens several at once, so a held-open connection would leave the others unaccepted and the page half-loaded.
- The playground's markdown preview uses [marked](https://github.com/markedjs/marked) 18.0.13, vendored under `web/vendor/` with recorded provenance and served from the binary — the demo needs no network. The preview renders into a sandboxed iframe, so template output containing markup is displayed rather than executed.

### Changed

- **Breaking: the package is now `zigjinja`.** The module, repository, and installed binaries were renamed from `vibe_jinja`/`vibe-jinja`. Consumers must update the dependency URL, `b.dependency("zigjinja", ...)`, and `@import("zigjinja")`; the installed executables are now `zigjinja-render-chat-template`, `zigjinja-demo`, and `zigjinja-web`, and the web demo reads `ZIGJINJA_WEB_PORT`/`ZIGJINJA_WEB_OPEN`.
- **Breaking: a malformed template is now an error rather than a shorter document.** Templates that silently truncated at a bad tag, or that relied on an unknown tag being skipped, now fail with `error.SyntaxError`. A stray end tag is still tolerated.
- **Breaking: `eval_file` is now `evalFile`.** The lint rule set requires camelCase function names; `eval` is unchanged. Call sites outside this repository must be updated. The private helpers behind them are now `evalFileTraced`/`evalTraced`, and the fixture-driven test helper is `evalFixture`.
- **Breaking: `time.Timer`'s accessors are now `elapsedNs`/`elapsedMs`/`elapsedUs`.** The wall-clock readers `timestamp`/`milliTimestamp`/`nanoTimestamp` keep the `std.time` names they mirror. The `Outcome.elapsed_us` struct field and the web demo's `elapsed_us` JSON field are unchanged — the rule covers functions, not fields or wire formats.
- `BuiltinFilters.mark_safe`/`mark_unsafe` are now `markSafe`/`markUnsafe`. The registered Jinja filter names `mark_safe` and `mark_unsafe` are unchanged, so no template is affected.
- The tree is clean under both linters, and `make lint` now gates on findings (`zlint --deny-warnings`, plus a check of `zlintpre`'s summary, which cannot signal through its exit status). 173 `avoid-as` sites became type annotations, 15 unused imports were removed, and 58 multi-line function parameter lists were joined.
- **Minimum Zig version is now 0.16.0.** The 0.15.2 toolchain no longer builds this package. Consumers must upgrade; `main` in the chat-template CLI now takes `std.process.Init`, matching the 0.16 entry-point signature.
- Add `src/time.zig` (exported as `zigjinja.time`) whose `timestamp`/`milliTimestamp`/`nanoTimestamp`/`Timer` mirror the `std.time` API 0.16 removed, and route filesystem calls through `std.Io.Dir`; both use the process-global `Io`. `Environment.init(allocator)`, the loader constructors, and the filter/test callback contracts are unchanged — no `Io` parameter was added to the public API.
- The AOT compiler emits 0.16 code: generated templates now build their output with `std.Io.Writer.Allocating` instead of the removed `std.ArrayList(u8).writer()`.
- Benchmarks time over `std.Io.Clock.awake`: `time.Timer` replaces the removed `std.time.Timer` for the roots that used it, and `aot_bench`'s own timer keeps its API. Measured resolution is unchanged at ~41.67ns on Apple Silicon.
- `root.zig` now references every re-exported module from a test, so `zig build test` actually compiles `src/`. This raised the suite from 620 to 664 tests.

## [1.3.1] - 2026-07-25

### Added

- Add and verify the exact Apache-2.0 community Qwen 3.5/3.6 v21.3 chat template, with source commit and checksum provenance.
- Add a dedicated `zig build test:qwen-fixed` suite covering all ten upstream scenarios: thinking controls, tool argument and response truncation, mid-conversation system prompts, parallel tools, deep agent history, error escalation, and JSON tool calls.
- Add Python-style `startswith` and `endswith` methods, Jinja `~` concatenation, mapping `.items()` iteration, and tuple loop-target unpacking required by current production chat templates.

### Changed

- Split VM call, stack, specialized-filter, loop, and macro-argument handling into focused helpers while preserving the existing public API.
- Isolate explicit-separator and whitespace `split` algorithms and centralize bytecode loop-end discovery.
- Refresh the Python comparison reference used by the release benchmark gate.

### Fixed

- Make `split` allocation-safe on partial construction and preserve Python whitespace/maxsplit behavior.
- Preserve outer loop variables and active loop state across nested `break`, `continue`, and empty-loop paths.
- Apply Jinja `{%-`, `{{-`, `-%}`, and `-}}` whitespace control to adjacent template data.
- Short-circuit boolean expressions, support lowercase `none`, and allow `is defined`/`is undefined` to guard missing names under strict undefined behavior.
- Parse complete positional call expressions such as `message.content` and resolve macro calls before strict variable lookup.

### Performance

- The refactor series remained performance-neutral in alternating baseline/candidate runs; no reproducible render regression was found.
- The 2026-07-25 release-candidate gate passed all four Python comparisons: 2.64x simple-template, 5.17x loop, 22.54x conditional, and 13.99x filter-chain average speedups.
- Steady-state comparison renders continue to make one backing-allocator allocation for the returned string.

## [1.2.0] - 2026-07-14

### Added

- Add a Python-compatible `split` filter and method-style filter calls such as `'a,b'.split(',')`.
- Support postfix attribute, item, slice, and call trailers after literals, parenthesized expressions, and call results.
- Support negated tests such as `value is not none`.
- Add chat-template regressions for method calls, indexing call results, negated tests, and malformed-template parser progress.
- Add retained public-API coverage for the 1.1 package surface.
- Add `zig build bench-check`, which requires all four Python render references and fails on average or median regressions.

### Changed

- Split bytecode types, generation, synchronous execution, and async-specialized execution into focused modules behind the existing public facade.
- Use a reusable thread-local render arena, retained up to 1 MiB, with a fresh arena for reentrant renders.
- Switch the comparison harness to nanosecond-resolution timers, median/p95 reporting, backing-allocation counts, and a generated Python reference file.
- Make the default test graph run every registered unit, integration, fixture, and public-API test root.
- Bound CLI JSON conversion to 256 nested containers and return `InputTooDeep` for deeper input.

### Fixed

- Guarantee parser progress for stray delimiters, unknown block statements, and malformed templates instead of repeatedly visiting the same token.
- Correct overlay and spontaneous-environment cache ownership across allocators and option sets.
- Align AST, bytecode, optimizer, macro/caller, attribute, item, hashing, and formatting semantics.
- Make `sort` and `dictsort` stable; correct `rejectattr`, list-producing filter ownership, recursive JSON formatting, and mixed numeric equality.
- Remove the unused eager 4 KiB render-arena output buffer.

### Performance

- The 2026-07-14 Apple Silicon comparison passed all four cross-language gates: 3.93x simple-template, 6.88x loop, 24.56x conditional, and 18.05x filter-chain average speedups over Python 3.13.3 with Jinja2 3.1.6.
- Steady-state comparison renders make one backing-allocator allocation for the returned string.

## [1.1.0] - 2026-01-15

### Added

- Add production-oriented Hugging Face chat-template support and 16 representative model fixtures, including Llama, ChatML, Mistral, Gemma, Phi, Qwen, Command-R, Falcon, Vicuna, Zephyr, OpenChat, ChatQA, Solar, Granite, and Alpaca formats.
- Add Python-style slice expressions and the `range`, `lipsum`, `dict`, `cycler`, `joiner`, and `namespace` globals.
- Add broader filter integration coverage and the testing/benchmarking guide.

### Changed

- Expand bytecode instructions and compiler handling for complex template patterns.
- Improve loop-context, parser, macro, call-block, and slice handling.

### Known limitations

- Python-style async execution remains a foundation rather than equivalent `async`/`await` behavior.
- Compatibility is validated by the included suites and production fixtures, not claimed for every Jinja2 extension or edge case.

## [1.0.0] - 2025-12-29

### Added

- Add core Jinja syntax: text, comments, raw blocks, expressions, loops, conditionals, macros, calls, assignments, scoped `with` blocks, filter blocks, inheritance, includes, imports, autoescape blocks, and loop-control extensions.
- Add variables, scalar/list/dictionary literals, arithmetic, comparisons, boolean logic, membership and test operators, filters, attribute/item access, inline conditionals, and function calls.
- Add built-in string, sequence, numeric, dictionary, escaping, formatting, selection, grouping, serialization, and utility filters.
- Add built-in type, value, numeric, string, comparison, membership, filter, and test predicates.
- Add filesystem, dictionary, function, package, prefix, choice, and module loaders.
- Add template caching, AST optimization, bytecode compilation, arena-backed rendering, string interning, and buffered output utilities.
- Add custom extension, filter, test, global, loader, undefined-behavior, sandbox, and runtime utility APIs.
- Add filesystem and memcached bytecode-cache backends.

### Technical baseline

- Minimum Zig version: 0.15.2.
- Runtime dependencies: Zig standard library only.
- License: MIT.
