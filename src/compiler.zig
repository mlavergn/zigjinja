//! The AST interpreter and the compile step that picks a render backend.
//!
//! `compile` emits bytecode unless the template uses a feature the VM lacks;
//! `CompiledTemplate.render` runs the VM when bytecode exists, else walks the AST.
const std = @import("std");
const provenance = @import("provenance.zig");
const stats = @import("stats.zig");
const llama_repr = @import("llama_repr.zig");
const lexer = @import("lexer.zig");
const methods = @import("methods.zig");
const environment = @import("environment.zig");
const nodes = @import("nodes.zig");
const context = @import("context.zig");
const exceptions = @import("exceptions.zig");
const value_mod = @import("value.zig");
const runtime_types = @import("runtime_types.zig");
const bytecode_mod = @import("bytecode.zig");
const loop_context_mod = @import("loop_context.zig");
const value_pool = @import("value_pool.zig");
const render_arena = @import("render_arena.zig");
const limited_allocator = @import("limited_allocator.zig");
const semantics = @import("semantics.zig");
const filters_mod = @import("filters.zig");
const tests_mod = @import("tests.zig");
const time = @import("time.zig");

/// Re-export optimized loop context
pub const OptimizedLoopContext = loop_context_mod.OptimizedLoopContext;

/// Re-export Value type for convenience
pub const Value = value_mod.Value;

/// Normalize a slice index (Python-style)
/// Handles negative indices: -1 means last element, -2 means second-to-last, etc.
fn normalizeIndex(idx: i64, len: i64) i64 {
    if (idx < 0) {
        return idx + len;
    }
    return idx;
}

/// Loop context for tracking loop state (for loops)
pub const LoopContext = struct {
    /// One-based iteration number.
    index: usize,
    /// Zero-based iteration number.
    index0: usize,
    /// Iterations remaining, counting the current one.
    revindex: usize,
    /// Iterations remaining after the current one.
    revindex0: usize,
    /// Whether this is the first iteration.
    first: bool,
    /// Whether this is the last iteration.
    last: bool,
    /// Number of items in the loop.
    length: usize,
    /// Previous item; never set by this type.
    previtem: ?Value,
    /// Next item; never set by this type.
    nextitem: ?Value,

    const Self = @This();

    /// Creates the state for the first iteration over `length` items.
    ///
    /// - `length`: Number of items in the loop.
    /// - Returns: The state at index 0.
    pub fn init(length: usize) Self {
        return Self{
            .index = 1,
            .index0 = 0,
            .revindex = length,
            .revindex0 = if (length > 0) length - 1 else 0,
            .first = true,
            .last = length <= 1,
            .length = length,
            .previtem = null,
            .nextitem = null,
        };
    }

    /// Moves the state to another iteration.
    ///
    /// - `current_index`: Zero-based index of the iteration now running.
    pub fn update(self: *Self, current_index: usize) void {
        self.index = current_index + 1;
        self.index0 = current_index;
        self.revindex = if (self.length > current_index) self.length - current_index else 0;
        self.revindex0 = if (self.length > current_index + 1) self.length - current_index - 1 else 0;
        self.first = current_index == 0;
        self.last = current_index + 1 >= self.length;
    }
};

/// Frame structure for tracking scope and variables during compilation
pub const Frame = struct {
    /// Label for the scope kind ("root", "macro", "for_loop", ...), borrowed.
    name: []const u8,
    /// Enclosing scope that lookups fall back to; null at the root.
    parent: ?*Frame,
    /// Variables bound in this scope; keys and values owned.
    variables: std.StringHashMap(Value),
    /// Legacy loop state, owned; destroyed by `deinit`.
    loop: ?*LoopContext,
    /// Optimized loop context (Phase 1 optimization - zero-allocation loops)
    opt_loop: ?*OptimizedLoopContext = null,
    /// Current block being executed (for super() support)
    current_block: ?*nodes.Block,
    /// Autoescape setting for this frame (inherits from parent if null)
    autoescape: ?bool,
    /// Allocator the variable keys and values are drawn from.
    allocator: std.mem.Allocator,

    const Self = @This();

    /// Creates an empty scope.
    ///
    /// - `name`: Scope label, borrowed.
    /// - `parent`: Enclosing scope, borrowed; it must outlive this frame.
    /// - `allocator`: Allocator the frame's variables are drawn from.
    /// - Returns: The frame; release with `deinit`.
    pub fn init(name: []const u8, parent: ?*Frame, allocator: std.mem.Allocator) Self {
        return Self{
            .name = name,
            .parent = parent,
            .variables = std.StringHashMap(Value).init(allocator),
            .loop = null,
            .opt_loop = null,
            .current_block = null,
            .autoescape = null,
            .allocator = allocator,
        };
    }

    /// Reports whether output in this scope is autoescaped.
    ///
    /// The nearest frame with an explicit setting wins; with none, the
    /// environment decides. Checks parent frames by iterative walk — the chain
    /// depth is template-driven, so no recursion here.
    ///
    /// - `env`: Environment consulted when no frame sets autoescape.
    /// - `template_name`: Template name passed to `env.shouldAutoescape`.
    /// - Returns: Whether to escape.
    pub fn getAutoescape(self: *Self, env: *environment.Environment, template_name: ?[]const u8) bool {
        var frame: ?*Self = self;
        while (frame) |f| : (frame = f.parent) {
            if (f.autoescape) |ae| {
                return ae;
            }
        }
        return env.shouldAutoescape(template_name);
    }

    /// Frees every variable name and value, and the legacy loop state.
    pub fn deinit(self: *Self) void {
        // Free variable keys AND values (both are owned by the frame)
        var iter = self.variables.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(self.allocator);
        }
        self.variables.deinit();

        // Free loop context if present
        if (self.loop) |loop| {
            self.allocator.destroy(loop);
        }
    }

    /// Resolves a variable in this frame or its parents (iterative walk).
    ///
    /// - `name`: Variable name.
    /// - Returns: The bound value, borrowed from the frame that holds it; null
    ///   if not found (caller should check context/environment).
    pub fn resolve(self: *Self, name: []const u8) ?Value {
        var frame: ?*Self = self;
        while (frame) |f| : (frame = f.parent) {
            if (f.variables.get(name)) |value| {
                return value;
            }
        }
        return null;
    }

    /// Resolves a loop attribute (e.g., `loop.index`) using the optimized loop
    /// context from this frame or the nearest parent (iterative walk).
    ///
    /// - `attr`: Attribute name after `loop.`.
    /// - Returns: The attribute; `previtem`/`nextitem` are borrowed from the
    ///   loop's items. Null if not in a loop or attribute not found.
    pub fn resolveLoopAttr(self: *Self, attr: []const u8) ?Value {
        var frame: ?*Self = self;
        while (frame) |f| : (frame = f.parent) {
            if (f.opt_loop) |opt| {
                return opt.resolveLoopAttr(attr);
            }
        }
        return null;
    }

    /// Finds the optimized loop context of this frame or the nearest parent
    /// (iterative walk).
    ///
    /// - Returns: The innermost enclosing loop, borrowed; null outside a loop.
    pub fn getOptLoop(self: *Self) ?*OptimizedLoopContext {
        var frame: ?*Self = self;
        while (frame) |f| : (frame = f.parent) {
            if (f.opt_loop) |opt| {
                return opt;
            }
        }
        return null;
    }

    /// Binds a variable in this frame, replacing and freeing any previous value.
    ///
    /// Optimized to avoid unnecessary string duplication if key already exists.
    ///
    /// - `name`: Variable name, copied on first binding.
    /// - `value`: Value to bind; ownership passes to the frame. On failure it is
    ///   freed, except when copying `name` is what failed.
    /// - Returns: Nothing; fails only on allocation.
    pub inline fn set(self: *Self, name: []const u8, value: Value) !void {
        // Check if key already exists to avoid unnecessary duplication
        if (self.variables.getEntry(name)) |entry| {
            // Key already exists, just update value
            entry.value_ptr.*.deinit(self.allocator);
            entry.value_ptr.* = value;
        } else {
            // New key, duplicate it
            const name_copy = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(name_copy);
            errdefer value.deinit(self.allocator);
            try self.variables.put(name_copy, value);
        }
    }
};

/// Sets this thread's string style to the one `env` renders in, so values
/// are written as Jinja2 writes them, or as llama.cpp's engine does under
/// `llama_cpp_semantics`.
///
/// - `env`: The environment rendering.
/// - Returns: The style to restore when the render ends.
fn enterStringStyle(env: *const environment.Environment) value_mod.StringStyle {
    const saved = value_mod.string_style;
    value_mod.string_style = .of(env.llama_cpp_semantics);
    return saved;
}

/// A template ready to render, with bytecode when the VM can run it.
///
/// With `bytecode` null, rendering walks the AST.
pub const CompiledTemplate = struct {
    /// Template AST, borrowed; owned by the environment's cache or the caller.
    template: *nodes.Template,
    /// Environment the template renders under, borrowed.
    environment: *environment.Environment,
    /// Program for the VM, owned; null when the template renders on the AST path.
    bytecode: ?bytecode_mod.Bytecode,
    /// Allocator the bytecode was drawn from.
    allocator: std.mem.Allocator,

    const Self = @This();

    /// Renders the template against a context.
    ///
    /// Runs the VM when bytecode exists and no provenance or statistics record
    /// is active, else walks the AST. Uses the thread-local render arena for all
    /// intermediate memory; only the final result uses the caller's allocator.
    /// Limits in `ctx.render_options` left by an earlier `renderWithOptions`
    /// still apply in part; see that function.
    ///
    /// - `ctx`: Variables and template state.
    /// - `allocator`: Allocator the result is drawn from.
    /// - Returns: The rendered text, owned by the caller; fails with the
    ///   template's runtime error or on allocation.
    pub fn render(self: *Self, ctx: *context.Context, allocator: std.mem.Allocator) ![]const u8 {
        const saved_style = enterStringStyle(self.environment);
        defer value_mod.string_style = saved_style;
        // Reuse the thread-local arena across renders: steady-state renders
        // touch the backing allocator only for the returned result string.
        var scoped = try render_arena.acquire(allocator);
        defer scoped.release();

        const arena_alloc = renderAllocator(&scoped);

        // Use bytecode if available, otherwise use AST interpretation
        const result = if (self.executableBytecode()) |bc| blk: {
            var vm = bytecode_mod.BytecodeVM.init(arena_alloc, bc, ctx);
            defer vm.deinit();
            break :blk try vm.execute();
        } else blk: {
            // Fall back to AST interpretation
            var compiler_inst = Compiler.init(self.environment, self.template.base.filename, arena_alloc);
            defer compiler_inst.deinit();

            var frame = Frame.init("root", null, arena_alloc);
            defer frame.deinit();

            break :blk try compiler_inst.visitTemplate(self.template, &frame, ctx);
        };

        // Copy result to caller's allocator (only allocation that escapes arena)
        return try allocator.dupe(u8, result);
    }

    /// Renders the template with async filters and tests enabled.
    ///
    /// Requires `enable_async` to be set to `true` on the environment. Always
    /// walks the AST, even when bytecode exists.
    ///
    /// **Note:** In Zig, async functions return async frames that must be awaited.
    /// This method properly handles async filters and tests when `enable_async` is true.
    ///
    /// - `ctx`: Context containing variables and template state.
    /// - `allocator`: Memory allocator for rendering; the result is drawn from it.
    /// - Returns: Rendered template output; the caller is responsible for freeing
    ///   it. Fails with `error.AsyncNotEnabled` when async mode is not enabled,
    ///   with template rendering errors, or with `error.OutOfMemory`.
    pub fn renderAsync(self: *Self, ctx: *context.Context, allocator: std.mem.Allocator) ![]const u8 {
        if (!self.environment.enable_async) {
            return error.AsyncNotEnabled;
        }
        const saved_style = enterStringStyle(self.environment);
        defer value_mod.string_style = saved_style;

        // Reuse the thread-local arena across renders (see render()).
        var scoped = try render_arena.acquire(allocator);
        defer scoped.release();

        const arena_alloc = renderAllocator(&scoped);

        // Always use AST interpretation for async - bytecode async executor is incomplete
        // (doesn't support filters, complex expressions, etc.)
        var compiler_inst = Compiler.init(self.environment, self.template.base.filename, arena_alloc);
        defer compiler_inst.deinit();

        var frame = Frame.init("root", null, arena_alloc);
        defer frame.deinit();

        // visitTemplate will automatically handle async filters/tests
        // when enable_async is true and filters/tests have is_async flag set
        const result = try compiler_inst.visitTemplate(self.template, &frame, ctx);

        // Copy result to caller's allocator (only allocation that escapes arena)
        return try allocator.dupe(u8, result);
    }

    /// Renders the template under render limits, with optional debug tracing.
    ///
    /// This method provides enhanced rendering with:
    /// - **Timeout enforcement**: Fails fast with TimeoutError if rendering exceeds timeout_ms
    /// - **Nesting and memory limits**: Fails with LimitExceeded past max_depth or max_bytes
    /// - **Debug tracing**: Logs filter/test execution with timing when debug_trace is enabled
    ///
    /// Use this for debugging hangs and performance issues, and for rendering
    /// a template whose author is not trusted to keep it small.
    ///
    /// The options are copied into `ctx.render_options` and stay there after
    /// the render returns.
    ///
    /// Example:
    /// ```zig
    /// const result = try compiled.renderWithOptions(ctx, allocator, .{
    ///     .timeout_ms = 5000,  // 5 second timeout
    ///     .debug_trace = true, // Enable filter tracing
    /// });
    /// ```
    ///
    /// - `ctx`: Context containing variables and template state.
    /// - `allocator`: Memory allocator for rendering; the result is drawn from it.
    /// - `options`: RenderOptions with the limits and debug_trace settings.
    /// - Returns: Rendered template output; the caller is responsible for freeing
    ///   it. Fails with `error.TimeoutError` when rendering exceeded `timeout_ms`,
    ///   `error.LimitExceeded` when macro calls nested past `max_depth` or the
    ///   render allocated past `max_bytes`, template rendering errors, or
    ///   `error.OutOfMemory`.
    pub fn renderWithOptions(self: *Self, ctx: *context.Context, allocator: std.mem.Allocator, options: environment.RenderOptions) ![]const u8 {
        const saved_style = enterStringStyle(self.environment);
        defer value_mod.string_style = saved_style;
        // Record start time for timeout checking
        const render_timer = time.Timer.start();

        // Store options in context for access during rendering
        ctx.render_options = options;

        // Log render start if tracing
        if (options.debug_trace) {
            std.debug.print("[RENDER] START template={s}\n", .{self.template.base.filename orelse "<string>"});
        }

        // Reuse the thread-local arena across renders (see render()).
        var scoped = try render_arena.acquire(allocator);
        defer scoped.release();

        // A byte budget sits over the arena, so every intermediate value counts.
        const render_alloc = renderAllocator(&scoped);
        var limited = limited_allocator.LimitedAllocator.init(render_alloc, options.max_bytes orelse std.math.maxInt(usize));
        const arena_alloc = if (options.max_bytes != null) limited.allocator() else render_alloc;

        // Check timeout before starting
        if (options.timeout_ms) |timeout| {
            const elapsed = render_timer.elapsedMs();
            if (elapsed > timeout) {
                if (options.debug_trace) {
                    std.debug.print("[RENDER] TIMEOUT before start (elapsed={d}ms, limit={d}ms)\n", .{ elapsed, timeout });
                }
                return exceptions.TemplateError.TimeoutError;
            }
        }

        // Use bytecode if available, otherwise use AST interpretation. The VM
        // reads the limits from `ctx.render_options`, set above.
        const result = if (self.executableBytecode()) |bc| blk: {
            var vm = bytecode_mod.BytecodeVM.init(arena_alloc, bc, ctx);
            defer vm.deinit();
            break :blk vm.execute() catch |err| return overBudget(err, &limited);
        } else blk: {
            // Fall back to AST interpretation with timeout checking
            var compiler_inst = Compiler.init(self.environment, self.template.base.filename, arena_alloc);
            defer compiler_inst.deinit();

            // Store start time and timeout in compiler for periodic checking
            compiler_inst.render_timer = render_timer;
            compiler_inst.render_timeout_ms = options.timeout_ms;
            compiler_inst.debug_trace = options.debug_trace;

            var frame = Frame.init("root", null, arena_alloc);
            defer frame.deinit();

            break :blk compiler_inst.visitTemplate(self.template, &frame, ctx) catch |err| return overBudget(err, &limited);
        };

        // Final timeout check
        if (options.timeout_ms) |timeout| {
            const elapsed = render_timer.elapsedMs();
            if (elapsed > timeout) {
                if (options.debug_trace) {
                    std.debug.print("[RENDER] TIMEOUT after completion (elapsed={d}ms, limit={d}ms)\n", .{ elapsed, timeout });
                }
                return exceptions.TemplateError.TimeoutError;
            }
        }

        if (options.debug_trace) {
            const elapsed = render_timer.elapsedMs();
            std.debug.print("[RENDER] COMPLETE template={s} elapsed={d}ms\n", .{ self.template.base.filename orelse "<string>", elapsed });
        }

        // Copy result to caller's allocator (only allocation that escapes arena)
        return try allocator.dupe(u8, result);
    }

    /// Report a byte-budget refusal as the limit rather than as the machine running out.
    ///
    /// A refused allocation surfaces as `OutOfMemory` or, where a filter or a
    /// global maps its failures, as `RuntimeError`, so the budget's own record is
    /// what decides: once it has refused, the render failed for the limit.
    ///
    /// - `err`: The error the render failed with.
    /// - `limited`: The budget the render ran under.
    /// - Returns: `LimitExceeded` once the budget has refused anything, else `err`.
    fn overBudget(err: anyerror, limited: *const limited_allocator.LimitedAllocator) anyerror {
        if (limited.exceeded) return exceptions.TemplateError.LimitExceeded;
        return err;
    }

    /// Frees the bytecode; the template AST is left to its owner.
    pub fn deinit(self: *Self) void {
        if (self.bytecode) |*bc| {
            bc.deinit();
        }
        // Template is owned by environment cache, don't free it
    }

    /// Choose the bytecode a render runs, or null to walk the AST. Only the
    /// AST visitors write input marks and record usage, so while a provenance
    /// or statistics record is active the AST runs even when bytecode exists;
    /// on the VM, marks would vanish and input would read as template text.
    ///
    /// - Returns: The bytecode, or null for the AST.
    fn executableBytecode(self: *Self) ?*bytecode_mod.Bytecode {
        if (provenance.active != null or stats.active != null) {
            @branchHint(.unlikely);
            return null;
        }
        return if (self.bytecode) |*bc| bc else null;
    }

    /// Choose the allocator a render's intermediate values come from: the
    /// render arena, made retaining while usage statistics are active,
    /// because they key values by address and the plain arena reuses a freed
    /// value's address for the next allocation (see stats.zig).
    ///
    /// - `scoped`: The render's arena scope.
    /// - Returns: The allocator; valid until `scoped` is released.
    fn renderAllocator(scoped: *const render_arena.ScopedArena) std.mem.Allocator {
        if (stats.active != null) return scoped.retainingAllocator();
        return scoped.allocator();
    }
};

/// Compiler - compiles and executes template AST
///
/// The Compiler transforms parsed template ASTs into executable code and provides
/// methods for rendering templates. It handles variable scoping, block inheritance,
/// filter and test application, and async execution.
pub const Compiler = struct {
    /// Environment supplying filters, tests, globals, the loader, and policy.
    environment: *environment.Environment,
    /// Name of the template being rendered, borrowed; null for a string template.
    filename: ?[]const u8,
    /// Allocator every intermediate value and rendered fragment is drawn from.
    allocator: std.mem.Allocator,

    // Frame stack for tracking scopes
    /// Frames pushed with `pushFrame`; the frames themselves are the caller's.
    frames: std.ArrayList(*Frame),
    /// Most recently pushed frame; null when none.
    current_frame: ?*Frame,

    // Debug/timeout fields (set by renderWithOptions)
    /// Started by `renderWithOptions` for the AST timeout check.
    render_timer: ?time.Timer = null,
    /// Timeout the AST path enforces, from `RenderOptions.timeout_ms`.
    render_timeout_ms: ?u64 = null,
    /// Whether filters and tests log entry, exit, and timing to stderr.
    debug_trace: bool = false,
    /// Macro calls in progress, checked against `RenderOptions.max_depth`
    macro_depth: usize = 0,

    const Self = @This();

    /// Creates a compiler with no frames and no limits set.
    ///
    /// - `env`: Environment to compile and render under, borrowed.
    /// - `filename`: Template name, borrowed; null for a string template.
    /// - `allocator`: Allocator for bytecode and intermediate values.
    /// - Returns: The compiler; release with `deinit`.
    pub fn init(env: *environment.Environment, filename: ?[]const u8, allocator: std.mem.Allocator) Self {
        return Self{
            .environment = env,
            .filename = filename,
            .allocator = allocator,
            .frames = std.ArrayList(*Frame).empty,
            .current_frame = null,
            .render_timer = null,
            .render_timeout_ms = null,
            .debug_trace = false,
        };
    }

    /// Frees the frame stack; the frames themselves belong to the caller.
    pub fn deinit(self: *Self) void {
        // Frames are managed by caller
        self.frames.deinit(self.allocator);
    }

    /// Wraps a template AST as a `CompiledTemplate`, generating bytecode on request.
    ///
    /// When the generator reports an expression the VM cannot run, the bytecode
    /// is dropped and the template renders on the AST path. No other fallback
    /// check runs here; the free function `compile` is what consults the
    /// unsupported-statement list and `llama_cpp_semantics`.
    ///
    /// - `template`: Template AST, borrowed; it must outlive the result.
    /// - `use_bytecode`: Whether to try generating bytecode.
    /// - Returns: The compiled template, owning any bytecode; fails only on allocation.
    pub fn compile(self: *Self, template: *nodes.Template, use_bytecode: bool) !CompiledTemplate {
        var bytecode: ?bytecode_mod.Bytecode = null;

        if (use_bytecode) {
            // Generate bytecode
            var generator = bytecode_mod.BytecodeGenerator.init(self.allocator);
            // NOTE: Don't defer deinit - ownership of bytecode transfers to CompiledTemplate
            // The bytecode will be freed when CompiledTemplate.deinit() is called

            var generated = try generator.generate(template);
            if (generator.unsupported) {
                generated.deinit();
            } else {
                bytecode = generated;
            }
        }

        return CompiledTemplate{
            .template = template,
            .environment = self.environment,
            .bytecode = bytecode,
            .allocator = self.allocator,
        };
    }

    /// Renders a whole template on the AST path.
    ///
    /// Installs a template reference in `ctx`, resolves `extends` and registers
    /// blocks, then renders the root ancestor's body when the template extends
    /// and its own body otherwise.
    ///
    /// - `node`: Template to render.
    /// - `frame`: Root scope.
    /// - `ctx`: Render context; gains the template reference and the blocks.
    /// - Returns: The rendered text, owned by the caller and drawn from the
    ///   compiler's allocator; fails with `error.RuntimeError` on a second
    ///   top-level `extends`, or with whatever a statement raises.
    pub fn visitTemplate(self: *Self, node: *nodes.Template, frame: *Frame, ctx: *context.Context) ![]const u8 {
        // Create template reference (self) and add to context
        // Use context's allocator since context owns and frees the template_ref
        const template_ref = try ctx.allocator.create(runtime_types.TemplateReference);
        template_ref.* = runtime_types.TemplateReference.init(ctx.allocator, node, ctx, self);
        ctx.setTemplateRef(template_ref);

        // First, handle extends statements (must be at top level)
        // Process extends before other statements to set up block inheritance
        var extends_processed = false;
        var body_start_idx: usize = 0;

        for (node.body.items, 0..) |stmt, i| {
            if (stmt.tag == .extends) {
                if (extends_processed) {
                    // Multiple extends - error (Jinja2 allows only one at top level)
                    return exceptions.TemplateError.RuntimeError;
                }
                const extends_stmt: *nodes.Extends = @ptrCast(@alignCast(stmt));
                try self.visitExtends(extends_stmt, frame, ctx, node);
                extends_processed = true;
                body_start_idx = i + 1;
            }
        }

        // Child blocks go at the front of the stack (index 0), including
        // overrides nested inside parent control-flow or block bodies.
        try self.registerBlocks(ctx, node.body.items[body_start_idx..], true, 0);

        // Now process the template body
        // In Jinja2, when a template extends:
        // - Parent template's body (non-block statements) are NOT rendered
        // - Only blocks are inherited from parent
        // - Child template's body IS rendered
        // - Blocks in child override parent blocks
        // - If child doesn't define a block, parent's block is used when referenced
        var output = std.ArrayList(u8).empty;
        defer output.deinit(self.allocator);

        // Extending templates render the root ancestor's layout. Block dispatch
        // below selects the most-derived registered override in that layout.
        var render_template = node;
        if (extends_processed) {
            while (render_template.parent) |parent| render_template = parent;
        }

        for (render_template.body.items) |stmt| {
            if (stmt.tag == .extends) continue;
            // Blocks are executed when encountered in body
            const stmt_output = try self.visitStatement(stmt, frame, ctx);
            defer self.allocator.free(stmt_output);
            try output.appendSlice(self.allocator, stmt_output);
        }

        return try output.toOwnedSlice(self.allocator);
    }

    fn registerBlocks(self: *Self, ctx: *context.Context, statements: []const *nodes.Stmt, prepend: bool, depth: usize) !void {
        if (depth >= 256) return exceptions.TemplateError.RuntimeError;
        for (statements) |stmt| {
            switch (stmt.tag) {
                .block => {
                    const block: *nodes.Block = @ptrCast(@alignCast(stmt));
                    if (prepend) try ctx.prependBlock(block.name, block) else try ctx.addBlock(block.name, block);
                    try self.registerBlocks(ctx, block.body.items, prepend, depth + 1);
                },
                .for_loop => {
                    const for_loop: *nodes.For = @ptrCast(@alignCast(stmt));
                    try self.registerBlocks(ctx, for_loop.body.items, prepend, depth + 1);
                    try self.registerBlocks(ctx, for_loop.else_body.items, prepend, depth + 1);
                },
                .if_stmt => {
                    const if_stmt: *nodes.If = @ptrCast(@alignCast(stmt));
                    try self.registerBlocks(ctx, if_stmt.body.items, prepend, depth + 1);
                    for (if_stmt.elif_bodies.items) |body| try self.registerBlocks(ctx, body.items, prepend, depth + 1);
                    try self.registerBlocks(ctx, if_stmt.else_body.items, prepend, depth + 1);
                },
                .with => try self.registerBlocks(ctx, @as(*nodes.With, @ptrCast(@alignCast(stmt))).body.items, prepend, depth + 1),
                .filter_block => try self.registerBlocks(ctx, @as(*nodes.FilterBlock, @ptrCast(@alignCast(stmt))).body.items, prepend, depth + 1),
                .call_block => try self.registerBlocks(ctx, @as(*nodes.CallBlock, @ptrCast(@alignCast(stmt))).body.items, prepend, depth + 1),
                else => {},
            }
        }
    }

    /// Error set for visitor methods
    pub const VisitError = std.mem.Allocator.Error || exceptions.TemplateError || value_mod.CallError || error{ Overflow, InvalidCharacter, UndefinedError };

    /// Renders one statement by dispatching on its tag.
    ///
    /// - `stmt`: Statement to render.
    /// - `frame`: Scope it runs in.
    /// - `ctx`: Render context.
    /// - Returns: The rendered text, owned by the caller and drawn from the
    ///   compiler's allocator; empty for statements that emit nothing.
    ///   `break`/`continue` surface as `error.BreakError`/`error.ContinueError`.
    pub fn visitStatement(self: *Self, stmt: *nodes.Stmt, frame: *Frame, ctx: *context.Context) VisitError![]const u8 {
        // Use switch statement for type-safe dispatch
        return switch (stmt.tag) {
            .output => {
                const output: *nodes.Output = @ptrCast(@alignCast(stmt));
                return try self.visitOutput(output, frame, ctx);
            },
            .comment => {
                // Comments produce no output
                return try self.allocator.dupe(u8, "");
            },
            .for_loop => {
                const for_stmt: *nodes.For = @ptrCast(@alignCast(stmt));
                return try self.visitFor(for_stmt, frame, ctx);
            },
            .if_stmt => {
                const if_stmt: *nodes.If = @ptrCast(@alignCast(stmt));
                return try self.visitIf(if_stmt, frame, ctx);
            },
            .continue_stmt => {
                const continue_stmt: *nodes.ContinueStmt = @ptrCast(@alignCast(stmt));
                return try self.visitContinue(continue_stmt, frame, ctx);
            },
            .break_stmt => {
                const break_stmt: *nodes.BreakStmt = @ptrCast(@alignCast(stmt));
                return try self.visitBreak(break_stmt, frame, ctx);
            },
            .macro => {
                const macro_stmt: *nodes.Macro = @ptrCast(@alignCast(stmt));
                return try self.visitMacro(macro_stmt, frame, ctx);
            },
            .call => {
                const call_stmt: *nodes.Call = @ptrCast(@alignCast(stmt));
                return try self.visitCall(call_stmt, frame, ctx);
            },
            .call_block => {
                const call_block_stmt: *nodes.CallBlock = @ptrCast(@alignCast(stmt));
                return try self.visitCallBlock(call_block_stmt, frame, ctx);
            },
            .set => {
                const set_stmt: *nodes.Set = @ptrCast(@alignCast(stmt));
                return try self.visitSet(set_stmt, frame, ctx);
            },
            .with => {
                const with_stmt: *nodes.With = @ptrCast(@alignCast(stmt));
                return try self.visitWith(with_stmt, frame, ctx);
            },
            .filter_block => {
                const filter_block_stmt: *nodes.FilterBlock = @ptrCast(@alignCast(stmt));
                return try self.visitFilterBlock(filter_block_stmt, frame, ctx);
            },
            .autoescape => {
                const autoescape_stmt: *nodes.Autoescape = @ptrCast(@alignCast(stmt));
                return try self.visitAutoescape(autoescape_stmt, frame, ctx);
            },
            .block => {
                const block_stmt: *nodes.Block = @ptrCast(@alignCast(stmt));
                return try self.visitBlock(block_stmt, frame, ctx);
            },
            .extends => {
                // Extends should be handled in visitTemplate, but handle here as fallback
                return try self.allocator.dupe(u8, "");
            },
            .include => {
                const include_stmt: *nodes.Include = @ptrCast(@alignCast(stmt));
                return try self.visitInclude(include_stmt, frame, ctx);
            },
            .import => {
                const import_stmt: *nodes.Import = @ptrCast(@alignCast(stmt));
                return try self.visitImport(import_stmt, frame, ctx);
            },
            .from_import => {
                const from_import_stmt: *nodes.FromImport = @ptrCast(@alignCast(stmt));
                return try self.visitFromImport(from_import_stmt, frame, ctx);
            },
            .expr_stmt => {
                const expr_stmt: *nodes.ExprStmt = @ptrCast(@alignCast(stmt));
                return try self.visitExprStmt(expr_stmt, frame, ctx);
            },
            .debug_stmt => {
                const debug_stmt: *nodes.DebugStmt = @ptrCast(@alignCast(stmt));
                return try self.visitDebugStmt(debug_stmt, frame, ctx);
            },
        };
    }

    /// Renders text and `{{ }}` expressions.
    ///
    /// Each value passes through the environment's finalize callback, then is
    /// escaped when the scope autoescapes and the value is not already safe. With
    /// provenance active, an unescaped string is written between input sentinels.
    ///
    /// - `node`: Output node.
    /// - `frame`: Scope it runs in.
    /// - `ctx`: Render context.
    /// - Returns: The rendered text, owned by the caller; fails with whatever an
    ///   expression raises.
    pub fn visitOutput(self: *Self, node: *nodes.Output, frame: *Frame, ctx: *context.Context) ![]const u8 {
        var output = std.ArrayList(u8).empty;
        defer output.deinit(self.allocator);

        // Check if autoescaping is enabled for this frame
        const template_name = if (node.base.base.filename) |f| f else null;
        const should_escape = frame.getAutoescape(self.environment, template_name);

        // Handle content first (plain text)
        if (node.content.len > 0) {
            try output.appendSlice(self.allocator, node.content);
        }

        // Then evaluate expressions and convert to string
        // Note: After optimization, an Output node can have both content AND expressions
        for (node.nodes.items) |*expr| {
            var expr_value = try self.visitExpression(expr, frame, ctx);
            defer expr_value.deinit(self.allocator);

            // llama.cpp's `gather_string_parts_recursive` refuses a list nested past its
            // limit, and walks the statements' results first: the value is one level down
            if (self.environment.llama_cpp_semantics and llama_repr.LlamaRepr.listNestedTooDeep(expr_value, 1)) {
                return exceptions.TemplateError.RuntimeError;
            }

            // Apply finalize callback if set - this allows transforming the value
            // before output (e.g., converting null to empty string)
            // Note: finalize returns a potentially new Value that we need to use
            const value_to_output = self.environment.applyFinalize(expr_value);

            // Apply autoescaping if enabled and value is not already escaped
            if (should_escape and !value_to_output.isEscaped()) {
                var escaped_value = try value_to_output.escape(self.allocator);
                defer escaped_value.deinit(self.allocator);
                const expr_str = try escaped_value.toString(self.allocator);
                defer self.allocator.free(expr_str);
                try output.appendSlice(self.allocator, expr_str);
            } else if (value_to_output == .string and provenance.active != null) {
                // Input runs go out between sentinels; see provenance.zig.
                try provenance.active.?.encode(&output, self.allocator, value_to_output.string);
            } else {
                const expr_str = try value_to_output.toString(self.allocator);
                defer self.allocator.free(expr_str);
                try output.appendSlice(self.allocator, expr_str);
            }
        }

        return try output.toOwnedSlice(self.allocator);
    }

    /// Rendered text -- a macro's result, a `set` block's body -- as a string
    /// value. With provenance active the text's sentinels become the value's
    /// parts; see provenance.zig.
    ///
    /// Parameters:
    /// - `text`: rendered output, owned by `self.allocator`; consumed.
    fn renderedToValue(self: *Self, text: []const u8) !value_mod.Value {
        const record = provenance.active orelse return .{ .string = text };
        const decoded = record.decode(text) catch return exceptions.TemplateError.RuntimeError;
        if (decoded.ptr != text.ptr) self.allocator.free(text);
        return .{ .string = decoded };
    }

    /// Evaluates an expression by dispatching on its kind.
    ///
    /// - `expr`: Expression to evaluate.
    /// - `frame`: Scope it evaluates in.
    /// - `ctx`: Render context.
    /// - Returns: The value, owned by the caller and drawn from the compiler's
    ///   allocator.
    pub fn visitExpression(self: *Self, expr: *nodes.Expression, frame: *Frame, ctx: *context.Context) (exceptions.TemplateError || std.mem.Allocator.Error || value_mod.CallError || error{ Overflow, InvalidCharacter })!value_mod.Value {
        return switch (expr.*) {
            .string_literal => |lit| try self.visitStringLiteral(lit, frame, ctx),
            .integer_literal => |lit| try self.visitIntegerLiteral(lit, frame, ctx),
            .float_literal => |lit| try self.visitFloatLiteral(lit, frame, ctx),
            .boolean_literal => |lit| try self.visitBooleanLiteral(lit, frame, ctx),
            .null_literal => |lit| try self.visitNullLiteral(lit, frame, ctx),
            .list_literal => |lit| try self.visitListLiteral(lit, frame, ctx),
            .dict_literal => |lit| try self.visitDictLiteral(lit, frame, ctx),
            .name => |name| try self.visitName(name, frame, ctx),
            .bin_expr => |bin| try self.visitBinExpr(bin, frame, ctx),
            .unary_expr => |unary| try self.visitUnaryExpr(unary, frame, ctx),
            .filter => |filter| try self.visitFilter(filter, frame, ctx),
            .getattr => |getattr| try self.visitGetattr(getattr, frame, ctx),
            .getitem => |getitem| try self.visitGetitem(getitem, frame, ctx),
            .test_expr => |test_node| try self.visitTest(test_node, frame, ctx),
            .cond_expr => |cond| try self.visitCondExpr(cond, frame, ctx),
            .call_expr => |call| try self.visitCallExpr(call, frame, ctx),
            .nsref => |nsref| try self.visitNSRef(nsref, frame, ctx),
            .slice => |slice| try self.visitSlice(slice, frame, ctx),
            .concat => |concat| try self.visitConcat(concat, frame, ctx),
            .environment_attribute => |env_attr| try self.visitEnvironmentAttribute(env_attr, frame, ctx),
            .extension_attribute => |ext_attr| try self.visitExtensionAttribute(ext_attr, frame, ctx),
            .imported_name => |imported| try self.visitImportedName(imported, frame, ctx),
            .internal_name => |internal| try self.visitInternalName(internal, frame, ctx),
            .context_reference => |ctx_ref| try self.visitContextReference(ctx_ref, frame, ctx),
            .derived_context_reference => |derived_ctx_ref| try self.visitDerivedContextReference(derived_ctx_ref, frame, ctx),
            .compare_chain => |chain| try self.visitCompareChain(chain, frame, ctx),
            // an unpacked argument is expanded by the call holding it, never evaluated alone
            .spread => exceptions.TemplateError.RuntimeError,
            .value_literal => |literal| try literal.value.deepCopy(self.allocator),
        };
    }

    /// Check if timeout has been exceeded (for renderWithOptions)
    /// Returns TimeoutError if timeout exceeded, otherwise null
    fn checkTimeout(self: *Self) !void {
        if (self.render_timeout_ms) |timeout| {
            const timer = self.render_timer orelse return;
            const elapsed = timer.elapsedMs();
            if (elapsed > timeout) {
                if (self.debug_trace) {
                    std.debug.print("[TIMEOUT] Execution timeout exceeded (elapsed={d}ms, limit={d}ms)\n", .{ elapsed, timeout });
                }
                return exceptions.TemplateError.TimeoutError;
            }
        }
    }

    /// Whether `name` is the `default` filter or its `d` alias.
    fn isDefaultFilter(name: []const u8) bool {
        return std.mem.eql(u8, name, "default") or std.mem.eql(u8, name, "d");
    }

    /// A name's value, or an undefined value when nothing binds it -- what
    /// `visitName` returns except under lenient undefined, where it returns "".
    fn resolveNameKeepUndefined(self: *Self, node: *nodes.Name, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        if (frame.resolve(node.name)) |val| {
            try stats.Stats.activeUsed(val);
            return try val.deepCopy(self.allocator);
        }
        const val = ctx.resolve(node.name);
        if (val == .undefined) return .{ .undefined = .{ .name = node.name, .behavior = val.undefined.behavior } };
        try stats.Stats.activeUsed(val);
        return try val.deepCopy(self.allocator);
    }

    /// Answer a binary operator as llama.cpp's engine does where zigjinja
    /// would answer otherwise (`exec_binary_op`, runtime.cpp:124 @171527522):
    /// `==` and `!=` by its equivalence; an undefined or none operand an error
    /// unless the operator is a membership test it allows or a concatenation
    /// with a string; two numbers by its arithmetic (`llamaArithmetic`); two
    /// strings compared in byte order; a string repeated by an integer; and
    /// any other pair an unknown operator.
    ///
    /// - `kind`: The operator's token.
    /// - `left`: The left operand.
    /// - `right`: The right operand.
    /// - Returns: The result, owned by the caller, or null to go on as
    ///   zigjinja does (string concatenation, list concatenation, membership).
    fn llamaBinary(self: *Self, kind: lexer.TokenKind, left: value_mod.Value, right: value_mod.Value) !?value_mod.Value {
        const op = semantics.BinaryOp.fromTokenKind(kind) orelse return null;
        switch (op) {
            .eq => return .{ .boolean = llama_repr.LlamaRepr.equal(left, right) },
            .ne => return .{ .boolean = !llama_repr.LlamaRepr.equal(left, right) },
            .and_op, .or_op => return null,
            else => {},
        }
        // Two lists meet only in `+`; anything else between them is an
        // unknown operator there. A list or mapping is no mapping's key.
        if (left == .list and right == .list and op != .add) return exceptions.TemplateError.RuntimeError;
        if (op == .in_op and right == .dict and (left == .list or left == .dict)) return exceptions.TemplateError.RuntimeError;
        const concat_with_string = op == .add and (isLlamaString(left) or isLlamaString(right));
        if (left == .undefined or right == .undefined) {
            if (right == .undefined and op == .in_op) return .{ .boolean = false };
            if (concat_with_string) return null;
            return exceptions.TemplateError.RuntimeError;
        }
        if (left == .null or right == .null) {
            if (right != .null and op == .in_op) return null;
            if (concat_with_string) return null;
            return exceptions.TemplateError.RuntimeError;
        }
        // An integer or a float, never a boolean (`is_val<value_int>`).
        const numbers = (left == .integer or left == .float) and (right == .integer or right == .float);
        switch (op) {
            .add => {
                if (numbers) return try llamaArithmetic(op, left, right);
                if (concat_with_string or (left == .list and right == .list)) return null;
                return exceptions.TemplateError.RuntimeError;
            },
            .sub, .div, .floor_div, .mod => {
                if (numbers) return try llamaArithmetic(op, left, right);
                return exceptions.TemplateError.RuntimeError;
            },
            .mul => {
                if (numbers) return try llamaArithmetic(op, left, right);
                if (isLlamaString(left) and right == .integer) return try self.repeatLlama(llamaStringText(left), right.integer);
                if (left == .integer and isLlamaString(right)) return try self.repeatLlama(llamaStringText(right), left.integer);
                return exceptions.TemplateError.RuntimeError;
            },
            .lt, .le, .gt, .ge => {
                if (numbers) return try llamaArithmetic(op, left, right);
                // UTF-8 byte order, which is code point order, as Python's
                // (v1.1.0, runtime.cpp:300 @171527522)
                if (!isLlamaString(left) or !isLlamaString(right)) return exceptions.TemplateError.RuntimeError;
                const order = std.mem.order(u8, llamaStringText(left), llamaStringText(right));
                return .{ .boolean = switch (op) {
                    .lt => order == .lt,
                    .le => order != .gt,
                    .gt => order == .gt,
                    else => order != .lt,
                } };
            },
            else => return null,
        }
    }

    /// llama.cpp's arithmetic and comparison of two numbers (runtime.cpp:183
    /// @1579b0254): computed in doubles, an integer read as `intAsFloat`
    /// reads it; `+`, `-` and `*` give an integer back
    /// (`value_mod.floatToInt`, saturating) unless an operand is a float, `/`
    /// always a float, and `//` floors, an integer pair exactly: dividing by
    /// zero raises and the most negative integer divided by -1 wraps. `%`
    /// follows Python (v1.1.1, runtime.cpp:218 @1579b0254): the result takes
    /// the divisor's sign, an integer pair exactly (`llamaModInt`), any other
    /// pair a float (`llamaModFloat`).
    ///
    /// - `op`: An arithmetic or ordering operator.
    /// - `left`, `right`: Integers or floats.
    /// - Returns: The result.
    fn llamaArithmetic(op: semantics.BinaryOp, left: value_mod.Value, right: value_mod.Value) exceptions.TemplateError!value_mod.Value {
        const a = if (left == .float) left.float else llama_repr.LlamaRepr.intAsFloat(left.integer);
        const b = if (right == .float) right.float else llama_repr.LlamaRepr.intAsFloat(right.integer);
        const is_float = left == .float or right == .float;
        switch (op) {
            .add, .sub, .mul => {
                const res = switch (op) {
                    .add => a + b,
                    .sub => a - b,
                    else => a * b,
                };
                return if (is_float) .{ .float = res } else .{ .integer = value_mod.floatToInt(res) };
            },
            .mod => {
                if (!is_float) return .{ .integer = try llamaModInt(left.integer, right.integer) };
                return .{ .float = llamaModFloat(a, b) };
            },
            .div => return .{ .float = a / b },
            .floor_div => {
                if (is_float) return .{ .float = @floor(a / b) };
                const x = left.integer;
                const y = right.integer;
                if (y == 0) return exceptions.TemplateError.DivisionByZero;
                if (y == -1) return .{ .integer = 0 -% x };
                var q = @divTrunc(x, y);
                if (@rem(x, y) != 0 and ((x < 0) != (y < 0))) q -= 1;
                return .{ .integer = q };
            },
            .lt => return .{ .boolean = a < b },
            .le => return .{ .boolean = a <= b },
            .gt => return .{ .boolean = a > b },
            .ge => return .{ .boolean = a >= b },
            else => return exceptions.TemplateError.RuntimeError,
        }
    }

    /// Python's `x % y` of two integers, as llama.cpp computes it
    /// (runtime.cpp:220 @1579b0254): the remainder takes `y`'s sign, a zero
    /// `y` raises, and `y` of -1 gives 0 (C's `INT64_MIN % -1` is undefined).
    ///
    /// - `x`: The dividend.
    /// - `y`: The divisor.
    /// - Returns: The remainder; `DivisionByZero` when `y` is zero.
    fn llamaModInt(x: i64, y: i64) exceptions.TemplateError!i64 {
        if (y == 0) return exceptions.TemplateError.DivisionByZero;
        if (y == -1) return 0;
        var r = @rem(x, y);
        if (r != 0 and ((r < 0) != (y < 0))) r += y;
        return r;
    }

    /// Python's `a % b` of two numbers, one a float, as llama.cpp computes
    /// it (runtime.cpp:236 @1579b0254): C's `fmod`, moved by `b` when its
    /// sign differs from `b`'s, and a zero signed as `b`.
    ///
    /// - `a`: The dividend.
    /// - `b`: The divisor.
    /// - Returns: The remainder; NaN when `b` is zero or `a` infinite.
    fn llamaModFloat(a: f64, b: f64) f64 {
        var rem = cFmod(a, b);
        if (rem != 0) {
            if ((rem < 0) != (b < 0)) rem += b;
        } else {
            rem = std.math.copysign(@as(f64, 0.0), b);
        }
        return rem;
    }

    /// C's `fmod`: the remainder of `a / b` truncated, with `a`'s sign; NaN
    /// when `b` is zero or `a` infinite.
    fn cFmod(a: f64, b: f64) f64 {
        if (b == 0 or std.math.isInf(a) or std.math.isNan(a) or std.math.isNan(b)) return std.math.nan(f64);
        if (std.math.isInf(b)) return a;
        return @rem(a, b);
    }

    /// A string repeated `count` times, Python's `'-' * 3` as llama.cpp
    /// writes it (runtime.cpp:276 @171527522): nothing for a count below one,
    /// and the copies keep the string's input marks.
    ///
    /// - `text`: The string.
    /// - `count`: How many times.
    /// - Returns: The new string, owned by the caller.
    fn repeatLlama(self: *Self, text: []const u8, count: i64) !value_mod.Value {
        if (count <= 0) return .{ .string = try self.allocator.dupe(u8, "") };
        const n: usize = @intCast(count);
        const pieces = try self.allocator.alloc([]const u8, n);
        defer self.allocator.free(pieces);
        @memset(pieces, text);
        if (provenance.active) |record| {
            if (try record.concat(pieces)) |joined| return .{ .string = joined };
        }
        return .{ .string = try std.mem.concat(self.allocator, u8, pieces) };
    }

    /// Write a non-string operand of a string concatenation as llama.cpp's
    /// engine reads it: none and undefined as nothing (its
    /// `workaround_concat_null_with_str`), a container, a number or a
    /// boolean as its `as_string` writes it.
    ///
    /// - `allocator`: Owns the returned string.
    /// - `val`: The non-string operand.
    /// - Returns: The string, owned by `allocator`, or null for a value this
    ///   does not cover, left to zigjinja's own conversion.
    fn llamaConcatPiece(allocator: std.mem.Allocator, val: value_mod.Value) !?[]u8 {
        return switch (val) {
            .null, .undefined => try allocator.dupe(u8, ""),
            .list, .dict, .boolean, .float, .integer => try llama_repr.LlamaRepr.asString(allocator, val),
            else => null,
        };
    }

    /// Report whether llama.cpp's engine takes `v` for a string (its
    /// `value_string`, which a safe string also is).
    ///
    /// - `v`: The operand.
    /// - Returns: True for a string or markup.
    fn isLlamaString(v: value_mod.Value) bool {
        return v == .string or v == .markup;
    }

    /// The text of a value `isLlamaString` accepts.
    ///
    /// - `v`: A string or markup.
    /// - Returns: Its text, borrowed from `v`.
    fn llamaStringText(v: value_mod.Value) []const u8 {
        return if (v == .markup) v.markup.content else v.string;
    }

    /// Report whether llama.cpp's engine coerces a filter's non-string input
    /// to a string first (`filter_expression`, runtime.cpp).
    ///
    /// - `name`: The filter's name, as written or canonical.
    /// - Returns: True for a filter that coerces.
    fn coercesToString(name: []const u8) bool {
        for ([_][]const u8{ "capitalize", "lower", "replace", "strip", "trim", "title", "upper", "wordcount" }) |f| {
            if (std.mem.eql(u8, name, f)) return true;
        }
        return false;
    }

    /// Usage statistics for a filter applied to `input`, as llama.cpp's
    /// `filter_expression` and `try_builtin_func` record them: the input,
    /// used, with the filter's canonical name -- unless the filter is one
    /// llama.cpp first coerces a non-string input to a new string for, which
    /// is what it records against -- and `tojson`, or `string` of a list or
    /// mapping, mark it used all the way down. See stats.zig.
    ///
    /// - `input`: The value the filter receives.
    /// - `name`: The filter's name, as written.
    /// - `as_filter`: Whether it was applied as a filter (`x | upper`,
    ///   `x | replace('a', 'b')`), which llama.cpp coerces for since v0.9.0,
    ///   rather than called as a method (`x.upper()`), which it does not.
    fn recordFilter(input: value_mod.Value, name: []const u8, as_filter: bool) !void {
        const canonical = llama_repr.LlamaRepr.canonicalFilter(name);
        const coerced = as_filter and input != .undefined and !isLlamaString(input) and coercesToString(canonical);
        if (!coerced) try stats.Stats.activeOp(input, canonical);
        if (std.mem.eql(u8, canonical, "tojson") or (std.mem.eql(u8, canonical, "string") and (input == .list or input == .dict))) {
            try stats.Stats.activeUsedDeep(input);
        }
    }

    /// Usage statistics for `object[index]`, as llama.cpp's
    /// `member_expression` records them: an integer index is `array_access`,
    /// a string one `object_access` (and, where the key is missing or the
    /// object no mapping, the key itself, tried as a builtin), and the
    /// result is used. See stats.zig.
    ///
    /// - `object`: The value subscripted.
    /// - `index`: The subscript.
    /// - `result`: What the subscript produced.
    fn recordGetItem(object: value_mod.Value, index: value_mod.Value, result: value_mod.Value) !void {
        if (object == .undefined) return;
        switch (index) {
            .integer => try stats.Stats.activeOp(object, "array_access"),
            .string => |key| {
                if (object != .dict or result == .undefined) try stats.Stats.activeOp(object, key);
                try stats.Stats.activeOp(object, "object_access");
            },
            else => try stats.Stats.activeUsed(object),
        }
        try stats.Stats.activeUsed(result);
    }

    /// Whether filter `name` on an unmarked string goes to the string method
    /// rather than zigjinja's own filter, which differs from llama.cpp's
    /// builtin: `strip` and `trim`, which strip Python's Unicode whitespace
    /// and take `chars` (v1.1.1, string.cpp:240 @1579b0254), and `replace`,
    /// whose count of 0 replaces nothing (value.cpp:881 @1579b0254).
    ///
    /// - `name`: The filter's name, as written.
    /// - Returns: True to call the method.
    fn filterIsMethodLlama(self: *const Self, name: []const u8) bool {
        if (!self.environment.llama_cpp_semantics) return false;
        const canonical = llama_repr.LlamaRepr.canonicalFilter(name);
        return std.mem.eql(u8, canonical, "strip") or std.mem.eql(u8, canonical, "replace");
    }

    /// Replaces `input` with its `as_string` where llama.cpp coerces it for
    /// filter `name` (`apply_filter_by_name`, value.cpp): a string filter on
    /// anything but a string or an undefined.
    ///
    /// - `allocator`: Owns the replacement.
    /// - `input`: The filter's input, owned; replaced in place.
    /// - `name`: The filter's name, as written.
    fn coerceForFilterLlama(allocator: std.mem.Allocator, input: *value_mod.Value, name: []const u8) !void {
        if (!coercesToString(name) or input.* == .undefined or isLlamaString(input.*)) return;
        switch (input.*) {
            .null, .list, .dict, .boolean, .float, .integer => {
                const coerced = try llama_repr.LlamaRepr.asString(allocator, input.*);
                input.deinit(allocator);
                input.* = .{ .string = coerced };
            },
            else => {},
        }
    }

    /// Applies filter `name` to `input` as llama.cpp's `apply_filter_by_name`
    /// does (value.cpp, v0.9.0): the alias resolved, the input coerced, the
    /// builtin looked up among the input type's and its arguments checked.
    ///
    /// - `name`: The filter's name, as written.
    /// - `input`: The input, borrowed.
    /// - `args`: Positional arguments after the input.
    /// - `kwargs`: Keyword arguments.
    /// - `ctx`: Render context.
    /// - Returns: The result, owned by the caller; fails with
    ///   `error.RuntimeError` where llama.cpp raises.
    fn applyFilterLlama(self: *Self, name: []const u8, input: value_mod.Value, args: []value_mod.Value, kwargs: *std.StringHashMap(value_mod.Value), ctx: *context.Context) !value_mod.Value {
        var item = try input.deepCopy(self.allocator);
        defer item.deinit(self.allocator);
        if (stats.active != null) try recordFilter(item, name, true);
        try coerceForFilterLlama(self.allocator, &item, name);
        const canonical = llama_repr.LlamaRepr.canonicalFilter(name);
        if (!llama_repr.LlamaRepr.hasBuiltin(item, canonical)) return exceptions.TemplateError.RuntimeError;
        if (!llama_repr.LlamaRepr.builtinArgsOk(item, canonical, args.len, kwargs)) return exceptions.TemplateError.RuntimeError;
        if (std.mem.eql(u8, canonical, "map") and item == .list and args.len > 0) return self.mapByFilterLlama(item, args, kwargs, ctx);
        if (item == .string and methods.string_builtins.has(name) and (provenance.Provenance.activePartsOf(item.string) != null or self.filterIsMethodLlama(name))) {
            if (try methods.Methods.callString(self.allocator, item.string, name, .{ .pos = args, .kw = kwargs })) |result| return result;
        }
        const filter = self.environment.getFilter(name) orelse self.environment.getFilter(canonical) orelse return exceptions.TemplateError.RuntimeError;
        return try filter.func(self.allocator, item, args, kwargs, ctx, self.environment);
    }

    /// `map` given a filter name rather than an attribute (llama.cpp v0.9.0,
    /// value.cpp): the filter applied to each item, with the arguments after
    /// the name.
    ///
    /// - `input`: The list, borrowed.
    /// - `args`: The filter's name, then its positional arguments.
    /// - `kwargs`: The filter's keyword arguments.
    /// - `ctx`: Render context.
    /// - Returns: A new list, owned by the caller; fails with
    ///   `error.RuntimeError` for a name that is not a string, or wherever
    ///   applying the filter raises.
    fn mapByFilterLlama(self: *Self, input: value_mod.Value, args: []value_mod.Value, kwargs: *std.StringHashMap(value_mod.Value), ctx: *context.Context) (exceptions.TemplateError || std.mem.Allocator.Error || value_mod.CallError || error{ Overflow, InvalidCharacter })!value_mod.Value {
        if (!isLlamaString(args[0])) return exceptions.TemplateError.RuntimeError;
        const name = llamaStringText(args[0]);
        const items = input.list.items.items;
        const result = try self.allocator.create(value_mod.List);
        result.* = value_mod.List.init(self.allocator);
        errdefer result.deinit(self.allocator);
        try result.items.ensureTotalCapacity(self.allocator, items.len);
        for (items) |item| {
            result.items.appendAssumeCapacity(try self.applyFilterLlama(name, item, args[1..], kwargs, ctx));
        }
        return .{ .list = result };
    }

    /// Applies a filter to an expression (`x | name(args)`).
    ///
    /// Optimized hot path for filter execution. Includes debug tracing and
    /// timeout checking when enabled via `renderWithOptions`. Under `default`,
    /// an unbound name reaches the filter as undefined even in lenient mode.
    ///
    /// - `node`: Filter expression.
    /// - `frame`: Scope it evaluates in.
    /// - `ctx`: Render context.
    /// - Returns: The filtered value, owned by the caller; fails with
    ///   `error.RuntimeError` for an unknown filter, `error.TimeoutError` past
    ///   the AST timeout, or whatever the filter raises.
    pub fn visitFilter(self: *Self, node: *nodes.FilterExpr, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        if (hasSpread(node.args.items)) {
            var expanded = try self.expandArgs(node.args.items, &node.kwargs, frame, ctx);
            defer expanded.deinit(self.allocator);
            var filter: nodes.FilterExpr = .{ .base = node.base, .node = node.node, .name = node.name, .args = expanded.args, .kwargs = expanded.kwargs };
            return self.visitFilter(&filter, frame, ctx);
        }
        // Check timeout before filter execution
        try self.checkTimeout();

        // Debug trace: log filter entry
        const filter_timer: ?time.Timer = if (self.debug_trace) .start() else null;
        if (self.debug_trace) {
            std.debug.print("[FILTER] {s} args={d} kwargs={d} ENTER\n", .{ node.name, node.args.items.len, node.kwargs.count() });
        }

        // Evaluate base expression. `default` must see an undefined name as
        // undefined, which `visitName` turns into "" under lenient undefined.
        var base_val = if (isDefaultFilter(node.name) and node.node == .name)
            try self.resolveNameKeepUndefined(node.node.name, frame, ctx)
        else
            try self.visitExpression(&node.node, frame, ctx);
        defer base_val.deinit(self.allocator);
        if (stats.active != null) try recordFilter(base_val, node.name, true);
        // llama.cpp turns a non-string input to a string filter into its
        // `as_string` first: `none | trim` is "None". Since v0.9.0
        // (`apply_filter_by_name`) with arguments too: `5 | replace('5', '6')`.
        if (self.environment.llama_cpp_semantics) try coerceForFilterLlama(self.allocator, &base_val, node.name);
        // llama.cpp resolves a filter among the input type's builtins only.
        if (self.environment.llama_cpp_semantics and !llama_repr.LlamaRepr.hasBuiltin(base_val, llama_repr.LlamaRepr.canonicalFilter(node.name))) {
            return exceptions.TemplateError.RuntimeError;
        }

        // Optimize: use stack-allocated array for small argument counts
        // For larger counts, fall back to ArrayList
        const max_stack_args = 8;
        var stack_args: [max_stack_args]value_mod.Value = undefined;
        var args: []value_mod.Value = undefined;
        var args_allocated = false;
        var args_list = std.ArrayList(value_mod.Value).empty;
        var initialized_args: usize = 0;
        defer {
            if (args_allocated) {
                for (args_list.items[0..initialized_args]) |*arg| arg.deinit(self.allocator);
                args_list.deinit(self.allocator);
            } else {
                for (stack_args[0..initialized_args]) |*arg| arg.deinit(self.allocator);
            }
        }

        if (node.args.items.len <= max_stack_args) {
            // Use stack-allocated array
            args = stack_args[0..node.args.items.len];
            for (node.args.items, 0..) |*arg_expr, i| {
                args[i] = try self.visitExpression(arg_expr, frame, ctx);
                initialized_args += 1;
            }
        } else {
            // Use ArrayList for larger argument lists
            args_allocated = true;
            try args_list.ensureTotalCapacity(self.allocator, node.args.items.len);
            for (node.args.items) |*arg_expr| {
                const arg_val = try self.visitExpression(arg_expr, frame, ctx);
                args_list.appendAssumeCapacity(arg_val);
                initialized_args += 1;
            }
            args = args_list.items;
        }

        // Evaluate kwargs
        var kwargs = std.StringHashMap(value_mod.Value).init(self.allocator);
        defer {
            var iter = kwargs.iterator();
            while (iter.next()) |entry| {
                entry.value_ptr.*.deinit(self.allocator);
            }
            kwargs.deinit();
        }
        var kwarg_iter = node.kwargs.iterator();
        while (kwarg_iter.next()) |entry| {
            var kwarg_expr = entry.value_ptr.*;
            const kwarg_val = try self.visitExpression(&kwarg_expr, frame, ctx);
            try kwargs.put(entry.key_ptr.*, kwarg_val);
        }

        if (self.environment.llama_cpp_semantics) {
            const canonical = llama_repr.LlamaRepr.canonicalFilter(node.name);
            if (!llama_repr.LlamaRepr.builtinArgsOk(base_val, canonical, args.len, &kwargs)) return exceptions.TemplateError.RuntimeError;
            if (std.mem.eql(u8, canonical, "map") and base_val == .list and args.len > 0) return self.mapByFilterLlama(base_val, args, &kwargs, ctx);
        }

        // A marked string's string filters are llama.cpp's builtins, which
        // carry the mark: `content|trim` is `content.strip()`. See methods.zig.
        // So are `strip`, `trim` and `replace` on any string, whose
        // builtins differ from zigjinja's filters (`filterIsMethodLlama`).
        if (base_val == .string and methods.string_builtins.has(node.name) and (provenance.Provenance.activePartsOf(base_val.string) != null or self.filterIsMethodLlama(node.name))) {
            if (try methods.Methods.callString(self.allocator, base_val.string, node.name, .{ .pos = args, .kw = &kwargs })) |result| return result;
        }

        // Get filter from environment
        const filter = self.environment.getFilter(node.name) orelse {
            if (self.debug_trace) {
                std.debug.print("[FILTER] {s} ERROR: filter not found\n", .{node.name});
            }
            return exceptions.TemplateError.RuntimeError;
        };

        // Check if async should be used
        const use_async = self.environment.enable_async and filter.is_async;

        // Apply filter (async or sync)
        const result = if (use_async) blk: {
            // Use async filter function if available
            if (filter.async_func) |async_func| {
                break :blk try async_func(
                    self.allocator,
                    base_val,
                    args,
                    &kwargs,
                    ctx,
                    self.environment,
                );
            } else {
                // Fall back to sync function if async not available
                break :blk try filter.func(
                    self.allocator,
                    base_val,
                    args,
                    &kwargs,
                    ctx,
                    self.environment,
                );
            }
        } else blk: {
            // Use sync filter function
            break :blk try filter.func(
                self.allocator,
                base_val,
                args,
                &kwargs,
                ctx,
                self.environment,
            );
        };

        // Debug trace: log filter exit with timing
        if (self.debug_trace) {
            const filter_elapsed = filter_timer.?.elapsedMs();
            std.debug.print("[FILTER] {s} EXIT ({d}ms)\n", .{ node.name, filter_elapsed });
        }

        return result;
    }

    /// Resolves a variable: frames first, then the context.
    ///
    /// Optimized hot path for variable resolution. An unbound name follows its
    /// undefined behavior: strict fails, lenient yields "", debug yields a
    /// marker string, chainable yields the undefined.
    ///
    /// - `node`: Name expression.
    /// - `frame`: Scope to search first.
    /// - `ctx`: Render context searched next.
    /// - Returns: A DEEP COPY of the value - caller owns the returned value;
    ///   fails with `error.UndefinedError` for an unbound name under strict.
    pub inline fn visitName(self: *Self, node: *nodes.Name, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        // Resolve variable from frame first
        if (frame.resolve(node.name)) |val| {
            try stats.Stats.activeUsed(val);
            // Return deep copy - caller owns it
            return try val.deepCopy(self.allocator);
        }

        // Then check context (this now returns undefined if not found)
        const val = ctx.resolve(node.name);

        // Handle undefined based on behavior
        if (val == .undefined) {
            // llama.cpp keeps an unknown name undefined, which a loop takes
            // as empty and an operator other than `+` with a string rejects.
            if (self.environment.llama_cpp_semantics) {
                // a macro is a function there, defined and truthy (v1.1.1,
                // value.h:774 @1579b0254), whatever the undefined behavior
                if (ctx.getMacro(node.name) != null) return self.newFunctionLlama(node.name, .macro);
                if (val.undefined.behavior != .strict) {
                    return .{ .undefined = .{ .name = node.name, .behavior = val.undefined.behavior } };
                }
            }
            return switch (val.undefined.behavior) {
                .strict => exceptions.TemplateError.UndefinedError,
                .lenient => value_mod.Value{ .string = try self.allocator.dupe(u8, "") },
                .debug => value_mod.Value{ .string = try self.allocator.print("{{ undefined variable '{s}' }}", .{node.name}) },
                .chainable => try val.deepCopy(self.allocator), // Return copy of undefined for chaining
            };
        }
        try stats.Stats.activeUsed(val);

        // Return deep copy - caller owns it
        return try val.deepCopy(self.allocator);
    }

    fn attributeFromUndefined(self: *Self, undefined_value: value_mod.Undefined, name: []const u8) !value_mod.Value {
        undefined_value.logAccess("getAttribute");
        if (undefined_value.behavior == .strict) return exceptions.TemplateError.UndefinedError;
        return semantics.undefinedValue(self.allocator, name, undefined_value.behavior, undefined_value.logger);
    }

    fn attributeFromDict(self: *Self, dict: *value_mod.Dict, name: []const u8) !value_mod.Value {
        if (dict.get(name)) |value| return value.deepCopy(self.allocator);
        return semantics.undefinedValue(self.allocator, name, self.environment.undefined_behavior, null);
    }

    fn attributeFromCustom(self: *Self, custom: *value_mod.CustomObject, name: []const u8) !value_mod.Value {
        if (try custom.getField(name, self.allocator)) |field| return field;
        if (try custom.getMethod(name, self.allocator)) |method| {
            const owned_name = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(owned_name);
            const callable = try self.allocator.create(value_mod.Callable);
            callable.* = .{
                .name = owned_name,
                .is_async = false,
                .callable_type = .function,
                .func = method,
            };
            return .{ .callable = callable };
        }
        return semantics.undefinedValue(self.allocator, name, self.environment.undefined_behavior, null);
    }

    fn attributeFromValue(self: *Self, object: value_mod.Value, name: []const u8) !value_mod.Value {
        return switch (object) {
            .dict => |dict| self.attributeFromDict(dict, name),
            .undefined => |undefined_value| self.attributeFromUndefined(undefined_value, name),
            .custom => |custom| self.attributeFromCustom(custom, name),
            // A missing attribute is undefined, as in Jinja2 -- `content[0].type`
            // on a string content is how templates ask "is this a block list".
            .list,
            .string,
            .integer,
            .float,
            .boolean,
            .null,
            .markup,
            => self.attributeFromUndefined(.{ .name = name, .behavior = self.environment.undefined_behavior }, name),
            .async_result,
            .callable,
            => exceptions.TemplateError.AttributeError,
        };
    }

    /// Reads an attribute (`obj.attr`).
    ///
    /// `loop.*` is answered from the enclosing loop. Dicts answer by key, custom
    /// objects by field then method; any other value yields undefined.
    ///
    /// - `node`: Attribute expression.
    /// - `frame`: Scope it evaluates in.
    /// - `ctx`: Render context.
    /// - Returns: The attribute, owned by the caller; fails with
    ///   `error.SecurityError` when the sandbox forbids the attribute,
    ///   `error.UndefinedError` on a strict undefined object, and
    ///   `error.AttributeError` on a callable or async result.
    pub fn visitGetattr(self: *Self, node: *nodes.Getattr, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        if (node.node == .name and std.mem.eql(u8, node.node.name.name, "loop")) {
            // `loop.previtem` and `loop.nextitem` are the loop's own items,
            // borrowed; the caller frees what it is given, so give a copy.
            if (frame.resolveLoopAttr(node.attr)) |value| return try value.deepCopy(self.allocator);
        }

        var object = try self.visitExpression(&node.node, frame, ctx);
        defer object.deinit(self.allocator);
        if (self.environment.sandboxed) {
            const sandbox_mod = @import("sandbox.zig");
            if (!sandbox_mod.isSafeAttribute(object, node.attr)) return exceptions.TemplateError.SecurityError;
        }
        const result = if (try self.builtinMemberLlama(object, node.attr)) |builtin| builtin else try self.attributeFromValue(object, node.attr);
        errdefer result.deinit(self.allocator);
        if (stats.active != null) {
            try stats.Stats.activeOp(object, node.attr);
            try stats.Stats.activeOp(object, "object_access");
            try stats.Stats.activeUsed(result);
        }
        return result;
    }
    /// Subscripts or slices a value (`obj[index]`, `obj[start:stop:step]`).
    ///
    /// - `node`: Subscript expression.
    /// - `frame`: Scope it evaluates in.
    /// - `ctx`: Render context.
    /// - Returns: The item or slice, owned by the caller; undefined for a missing
    ///   item; fails as `semantics.getItem` does, or with `error.RuntimeError`
    ///   on a zero slice step.
    pub fn visitGetitem(self: *Self, node: *nodes.Getitem, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        // Evaluate the object expression
        var obj_val = try self.visitExpression(&node.node, frame, ctx);
        defer obj_val.deinit(self.allocator);

        // Check if this is a slice expression
        if (node.arg == .slice) {
            try stats.Stats.activeOp(obj_val, "slice");
            return try self.evaluateSlice(obj_val, node.arg.slice, frame, ctx);
        }

        // Evaluate the index/key expression
        var index_val = try self.visitExpression(&node.arg, frame, ctx);
        defer index_val.deinit(self.allocator);

        // llama.cpp subscripts only a list, a mapping or a string with a
        // non-string key; `none[0]` is an error there.
        if (self.environment.llama_cpp_semantics and index_val != .string and obj_val != .list and obj_val != .dict and obj_val != .string and obj_val != .undefined) {
            return exceptions.TemplateError.RuntimeError;
        }
        if (self.environment.llama_cpp_semantics and obj_val == .dict and (index_val == .list or index_val == .dict)) {
            return exceptions.TemplateError.RuntimeError;
        }
        const builtin: ?value_mod.Value = if (index_val == .string) try self.builtinMemberLlama(obj_val, index_val.string) else null;
        const result = builtin orelse try semantics.getItem(self.allocator, obj_val, index_val, self.environment.undefined_behavior);
        errdefer result.deinit(self.allocator);
        if (stats.active != null) try recordGetItem(obj_val, index_val, result);
        return result;
    }

    /// A member llama.cpp answers with one of its builtin functions, where
    /// zigjinja would answer undefined (`member_expression`, runtime.cpp:889
    /// @1579b0254): `name` on a string or a list that has a builtin of that
    /// name, or on a mapping that has no such key but the builtin -- truthy and
    /// defined, as a function is (v1.1.1, value.h:774 @1579b0254) -- and any
    /// member of a function, which has no attributes (value.cpp:1570
    /// @1579b0254): undefined.
    ///
    /// - `object`: The value whose member is read.
    /// - `name`: The member's name.
    /// - Returns: The member, owned by the caller; null to read it as
    ///   zigjinja does.
    fn builtinMemberLlama(self: *Self, object: value_mod.Value, name: []const u8) !?value_mod.Value {
        if (!self.environment.llama_cpp_semantics) return null;
        switch (object) {
            .callable => return .{ .undefined = .{ .name = "object_property", .behavior = self.environment.undefined_behavior } },
            .string, .markup, .list, .dict => {},
            else => return null,
        }
        // nearly every member read names no builtin, so this answers it
        // before a mapping pays for a key lookup
        if (!llama_repr.LlamaRepr.hasBuiltin(object, name)) return null;
        // a mapping's `default` is commented out of its builtins there
        // (value.cpp:1409 @1579b0254), though `|default` applies
        if (object == .dict and (std.mem.eql(u8, name, "default") or object.dict.map.contains(name))) return null;
        return try self.newFunctionLlama(name, .method);
    }

    /// A function value named `name`, as llama.cpp answers a macro or a
    /// builtin read as a value rather than called.
    ///
    /// - `name`: The function's name; borrowed and copied.
    /// - `kind`: `.macro` for a macro, `.method` for a builtin.
    /// - Returns: A `.callable` owned by the caller.
    fn newFunctionLlama(self: *Self, name: []const u8, kind: value_mod.Callable.CallableType) !value_mod.Value {
        const callable = try self.allocator.create(value_mod.Callable);
        errdefer self.allocator.destroy(callable);
        callable.* = value_mod.Callable.init(try self.allocator.dupe(u8, name), kind, false);
        return .{ .callable = callable };
    }

    /// Evaluate slice expression on a value
    /// Handles [start:stop:step] syntax like Python
    fn evaluateSlice(self: *Self, obj: value_mod.Value, slice: *nodes.Slice, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        // Get start, stop, step values (evaluate if present)
        var start_val: ?i64 = null;
        var stop_val: ?i64 = null;
        var step_val: i64 = 1;

        if (slice.start) |start_expr| {
            var start_copy = start_expr;
            const val = try self.visitExpression(&start_copy, frame, ctx);
            defer val.deinit(self.allocator);
            start_val = val.toInteger();
        }

        if (slice.stop) |stop_expr| {
            var stop_copy = stop_expr;
            const val = try self.visitExpression(&stop_copy, frame, ctx);
            defer val.deinit(self.allocator);
            stop_val = val.toInteger();
        }

        if (slice.step) |step_expr| {
            var step_copy = step_expr;
            const val = try self.visitExpression(&step_copy, frame, ctx);
            defer val.deinit(self.allocator);
            step_val = val.toInteger() orelse 1;
            if (step_val == 0) {
                return exceptions.TemplateError.RuntimeError; // step cannot be zero
            }
        }

        // Apply slice based on object type
        return switch (obj) {
            .list => |l| try self.sliceList(l, start_val, stop_val, step_val),
            .string => |s| try self.sliceString(s, start_val, stop_val, step_val),
            else => exceptions.TemplateError.TypeError,
        };
    }

    /// Slice a list value
    fn sliceList(self: *Self, list: *value_mod.List, start: ?i64, stop: ?i64, step: i64) !value_mod.Value {
        const len: i64 = @intCast(list.items.items.len);

        // Resolve slice bounds (Python-style)
        var actual_start: i64 = undefined;
        var actual_stop: i64 = undefined;

        if (step > 0) {
            // Forward slice
            actual_start = if (start) |s| normalizeIndex(s, len) else 0;
            actual_stop = if (stop) |s| normalizeIndex(s, len) else len;
            // Clamp values
            actual_start = @max(0, @min(actual_start, len));
            actual_stop = @max(0, @min(actual_stop, len));
        } else {
            // Backward slice
            actual_start = if (start) |s| normalizeIndex(s, len) else len - 1;
            actual_stop = if (stop) |s| normalizeIndex(s, len) else -1;
            // For negative step, start defaults to len-1, stop defaults to -1 (meaning beginning)
            actual_start = @max(-1, @min(actual_start, len - 1));
            actual_stop = @max(-1, @min(actual_stop, len));
        }

        // Create result list
        const result_list = try self.allocator.create(value_mod.List);
        result_list.* = value_mod.List.init(self.allocator);
        errdefer result_list.deinit(self.allocator);
        try result_list.items.ensureTotalCapacity(self.allocator, list.items.items.len);

        // Collect items according to slice
        var i = actual_start;
        if (step > 0) {
            while (i < actual_stop) : (i += step) {
                if (i >= 0 and i < len) {
                    const item = list.items.items[@intCast(i)];
                    const copied = try item.deepCopy(self.allocator);
                    result_list.items.appendAssumeCapacity(copied);
                }
            }
        } else {
            while (i > actual_stop) : (i += step) {
                if (i >= 0 and i < len) {
                    const item = list.items.items[@intCast(i)];
                    const copied = try item.deepCopy(self.allocator);
                    result_list.items.appendAssumeCapacity(copied);
                }
            }
        }

        return value_mod.Value{ .list = result_list };
    }

    /// Slice a string value
    fn sliceString(self: *Self, str: []const u8, start: ?i64, stop: ?i64, step: i64) !value_mod.Value {
        const len: i64 = @intCast(str.len);

        // Resolve slice bounds (Python-style)
        var actual_start: i64 = undefined;
        var actual_stop: i64 = undefined;

        if (step > 0) {
            actual_start = if (start) |s| normalizeIndex(s, len) else 0;
            actual_stop = if (stop) |s| normalizeIndex(s, len) else len;
            actual_start = @max(0, @min(actual_start, len));
            actual_stop = @max(0, @min(actual_stop, len));
        } else {
            actual_start = if (start) |s| normalizeIndex(s, len) else len - 1;
            actual_stop = if (stop) |s| normalizeIndex(s, len) else -1;
            actual_start = @max(-1, @min(actual_start, len - 1));
            actual_stop = @max(-1, @min(actual_stop, len));
        }

        // Build result string
        var result = std.ArrayList(u8).empty;
        errdefer result.deinit(self.allocator);
        try result.ensureTotalCapacity(self.allocator, str.len);

        var i = actual_start;
        if (step > 0) {
            while (i < actual_stop) : (i += step) {
                if (i >= 0 and i < len) {
                    result.appendAssumeCapacity(str[@intCast(i)]);
                }
            }
        } else {
            while (i > actual_stop) : (i += step) {
                if (i >= 0 and i < len) {
                    result.appendAssumeCapacity(str[@intCast(i)]);
                }
            }
        }

        const sliced = try result.toOwnedSlice(self.allocator);
        // A slice of input is input, as llama.cpp's string `slice` marks it
        // (`mark_input_based_on`, value.cpp:1021 @171527522).
        if (provenance.active) |record| {
            if (record.allInput(str)) {
                defer self.allocator.free(sliced);
                return value_mod.Value{ .string = try record.markInput(sliced) };
            }
        }
        return value_mod.Value{ .string = sliced };
    }

    /// Evaluates a binary expression.
    ///
    /// `and` and `or` short-circuit and return an operand, as in Python; every
    /// other operator goes through `semantics.evalBinary`.
    ///
    /// - `node`: Binary expression.
    /// - `frame`: Scope it evaluates in.
    /// - `ctx`: Render context.
    /// - Returns: The result, owned by the caller; "" for an operator
    ///   `semantics` does not know; fails as `semantics.evalBinary` does.
    pub fn visitBinExpr(self: *Self, node: *nodes.BinExpr, frame: *Frame, ctx: *context.Context) (exceptions.TemplateError || std.mem.Allocator.Error || value_mod.CallError || error{ Overflow, InvalidCharacter })!value_mod.Value {
        var left_val = try self.visitExpression(&node.left, frame, ctx);

        // `and` and `or` return an operand, as in Jinja2 and Python:
        // `message.get('name') or message['role']` is a string. They
        // short-circuit, so a guarded StrictUndefined name or helper call is
        // never evaluated eagerly.
        if (node.op == .AND or node.op == .OR) {
            const left_truthy = left_val.isTruthy() catch |err| {
                left_val.deinit(self.allocator);
                return err;
            };
            if (left_truthy == (node.op == .OR)) return left_val;
            left_val.deinit(self.allocator);
            return try self.visitExpression(&node.right, frame, ctx);
        }
        defer left_val.deinit(self.allocator);

        var right_val = try self.visitExpression(&node.right, frame, ctx);
        defer right_val.deinit(self.allocator);

        return self.binaryValues(node.op, left_val, right_val);
    }

    /// Applies a binary operator other than `and` and `or` to two evaluated
    /// operands (llama.cpp's `exec_binary_op`, runtime.cpp:120 @b1b770d90).
    ///
    /// - `op`: Operator token kind.
    /// - `left_val`, `right_val`: The operands; borrowed.
    /// - Returns: The result, owned by the caller.
    fn binaryValues(self: *Self, op_kind: lexer.TokenKind, left_val: value_mod.Value, right_val: value_mod.Value) (exceptions.TemplateError || std.mem.Allocator.Error || value_mod.CallError || error{ Overflow, InvalidCharacter })!value_mod.Value {
        const node = struct { op: lexer.TokenKind }{ .op = op_kind };
        if (self.environment.llama_cpp_semantics) {
            if (try self.llamaBinary(node.op, left_val, right_val)) |result| return result;
        }
        // A string `+` anything else is llama.cpp's: the other side as its
        // `as_string` writes it, none and undefined as nothing.
        if (self.environment.llama_cpp_semantics and node.op == .ADD and isLlamaString(left_val) != isLlamaString(right_val)) {
            const string_on_left = isLlamaString(left_val);
            if (try llamaConcatPiece(self.allocator, if (string_on_left) right_val else left_val)) |other| {
                defer self.allocator.free(other);
                const pieces: [2][]const u8 = if (string_on_left) .{ llamaStringText(left_val), other } else .{ other, llamaStringText(right_val) };
                if (provenance.active) |record| {
                    if (try record.concat(&pieces)) |joined| return .{ .string = joined };
                }
                return .{ .string = try std.mem.concat(self.allocator, u8, &pieces) };
            }
        }
        // String `+` keeps each side's parts; see provenance.zig.
        if (node.op == .ADD and left_val == .string and right_val == .string) {
            if (provenance.active) |record| {
                if (try record.concat(&.{ left_val.string, right_val.string })) |joined| return .{ .string = joined };
            }
        }
        // Check for 'not in' - if left is a unary NOT with IN, handle specially
        // Actually, we handle 'not in' by checking if the left expression is a unary NOT
        // For now, we'll handle IN and check for negation in a different way
        // The parser creates a BinExpr with IN, and we need to check if it was negated
        // Let's handle it in the parser by creating a special marker, or handle it here

        const op = semantics.BinaryOp.fromTokenKind(node.op) orelse
            return value_mod.Value{ .string = try self.allocator.dupe(u8, "") };
        return semantics.evalBinary(self.allocator, left_val, right_val, op);
    }

    /// Evaluates a comparison chain, `a < b <= c`: each operand once, left to
    /// right, stopping at the first false comparison, whose result it
    /// returns (llama.cpp's `comparison_chain_expression::execute_impl`,
    /// runtime.cpp:314 @b1b770d90).
    ///
    /// - `node`: The chain.
    /// - `frame`: Scope it evaluates in.
    /// - `ctx`: Render context.
    /// - Returns: The last comparison evaluated, owned by the caller.
    pub fn visitCompareChain(self: *Self, node: *nodes.CompareChain, frame: *Frame, ctx: *context.Context) (exceptions.TemplateError || std.mem.Allocator.Error || value_mod.CallError || error{ Overflow, InvalidCharacter })!value_mod.Value {
        var left_val = try self.visitExpression(&node.operands.items[0], frame, ctx);
        defer left_val.deinit(self.allocator);
        var result: value_mod.Value = .{ .boolean = true };
        errdefer result.deinit(self.allocator);
        for (node.ops.items, 0..) |op, i| {
            var right_val = try self.visitExpression(&node.operands.items[i + 1], frame, ctx);
            errdefer right_val.deinit(self.allocator);
            result.deinit(self.allocator);
            result = .{ .boolean = false };
            var compared = try self.binaryValues(op.kind, left_val, right_val);
            if (op.negate) {
                const truthy = compared.isTruthy() catch |err| {
                    compared.deinit(self.allocator);
                    return err;
                };
                compared.deinit(self.allocator);
                compared = .{ .boolean = !truthy };
            }
            result = compared;
            const holds = try result.isTruthy();
            left_val.deinit(self.allocator);
            left_val = right_val;
            if (!holds) break; // as `and`: the operands after it are not evaluated
        }
        return result;
    }

    /// Whether any argument is unpacked, `*expr` or `**expr`.
    fn hasSpread(args: []const nodes.Expression) bool {
        for (args) |argument| if (argument == .spread) return true;
        return false;
    }

    /// The arguments of a call with unpacked ones, evaluated: each one a
    /// `ValueLiteral`, owned by the struct.
    const ExpandedArgs = struct {
        args: std.ArrayList(nodes.Expression) = .empty,
        kwargs: std.StringHashMap(nodes.Expression),

        fn deinit(self: *ExpandedArgs, allocator: std.mem.Allocator) void {
            for (self.args.items) |*argument| argument.deinit(allocator);
            self.args.deinit(allocator);
            var iterator = self.kwargs.iterator();
            while (iterator.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                entry.value_ptr.*.deinit(allocator);
            }
            self.kwargs.deinit();
        }
    };

    fn valueNode(self: *Self, val: value_mod.Value) std.mem.Allocator.Error!nodes.Expression {
        const literal = self.allocator.create(nodes.ValueLiteral) catch |err| {
            val.deinit(self.allocator);
            return err;
        };
        literal.* = .{ .base = .{ .lineno = 0, .filename = null, .environment = null }, .value = val };
        return .{ .value_literal = literal };
    }

    fn putKwarg(self: *Self, expanded: *ExpandedArgs, key: []const u8, val: value_mod.Value, replace: bool) !void {
        if (expanded.kwargs.getPtr(key)) |existing| {
            if (!replace) {
                val.deinit(self.allocator);
                return;
            }
            const expression = try self.valueNode(val);
            existing.deinit(self.allocator);
            existing.* = expression;
            return;
        }
        const owned_key = self.allocator.dupe(u8, key) catch |err| {
            val.deinit(self.allocator);
            return err;
        };
        const expression = self.valueNode(val) catch |err| {
            self.allocator.free(owned_key);
            return err;
        };
        expanded.kwargs.put(owned_key, expression) catch |err| {
            self.allocator.free(owned_key);
            expression.deinit(self.allocator);
            return err;
        };
    }

    /// Evaluates the arguments of a call that unpacks some, as llama.cpp's
    /// `exec_call_args` (runtime.cpp:328 @b1b770d90) does: `*` takes a list
    /// and adds its items as positional arguments, `**` takes a dict and adds
    /// its entries as keyword arguments, in its order.
    ///
    /// - `args`, `kwargs`: The call's arguments; borrowed.
    /// - Returns: The arguments as values, owned by the caller; fails with
    ///   `error.RuntimeError` when `*` is given no list or `**` no dict.
    fn expandArgs(self: *Self, args: []nodes.Expression, kwargs: ?*std.StringHashMap(nodes.Expression), frame: *Frame, ctx: *context.Context) !ExpandedArgs {
        var expanded: ExpandedArgs = .{ .kwargs = std.StringHashMap(nodes.Expression).init(self.allocator) };
        errdefer expanded.deinit(self.allocator);
        for (args) |*argument| {
            if (argument.* != .spread) {
                const val = try self.visitExpression(argument, frame, ctx);
                const expression = try self.valueNode(val);
                expanded.args.append(self.allocator, expression) catch |err| {
                    expression.deinit(self.allocator);
                    return err;
                };
                continue;
            }
            const spread = argument.spread;
            var val = try self.visitExpression(&spread.argument, frame, ctx);
            defer val.deinit(self.allocator);
            if (spread.is_kwargs) {
                if (val != .dict) return exceptions.TemplateError.RuntimeError;
                var iterator = val.dict.map.iterator();
                while (iterator.next()) |entry| {
                    try self.putKwarg(&expanded, entry.key_ptr.*, try entry.value_ptr.deepCopy(self.allocator), false);
                }
            } else {
                if (val != .list) return exceptions.TemplateError.RuntimeError;
                for (val.list.items.items) |item| {
                    const expression = try self.valueNode(try item.deepCopy(self.allocator));
                    expanded.args.append(self.allocator, expression) catch |err| {
                        expression.deinit(self.allocator);
                        return err;
                    };
                }
            }
        }
        if (kwargs) |map| {
            var iterator = map.iterator();
            while (iterator.next()) |entry| {
                const val = try self.visitExpression(entry.value_ptr, frame, ctx);
                try self.putKwarg(&expanded, entry.key_ptr.*, val, true);
            }
        }
        return expanded;
    }

    fn visitTestSubject(self: *Self, node: *nodes.TestExpr, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        const inspects_definition = std.mem.eql(u8, node.name, "defined") or std.mem.eql(u8, node.name, "undefined");
        if (!inspects_definition or node.node != .name) return self.visitExpression(&node.node, frame, ctx);

        const name = node.node.name.name;
        if (frame.resolve(name)) |resolved| {
            try stats.Stats.activeUsed(resolved);
            return resolved.deepCopy(self.allocator);
        }
        const resolved = ctx.resolve(name);
        if (resolved != .undefined) try stats.Stats.activeUsed(resolved);
        // a macro is a defined function there (`visitName`)
        if (resolved == .undefined and self.environment.llama_cpp_semantics and ctx.getMacro(name) != null) {
            return self.newFunctionLlama(name, .macro);
        }
        return resolved.deepCopy(self.allocator);
    }

    /// Evaluates a test expression (`value is name(args)`).
    ///
    /// Includes debug tracing when enabled via `renderWithOptions`. `defined`
    /// and `undefined` see an unbound name as undefined even under strict.
    ///
    /// - `node`: Test expression.
    /// - `frame`: Scope it evaluates in.
    /// - `ctx`: Render context.
    /// - Returns: A boolean; fails with `error.RuntimeError` for an unknown test
    ///   or `error.TimeoutError` past the AST timeout.
    pub fn visitTest(self: *Self, node: *nodes.TestExpr, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        if (hasSpread(node.args.items)) {
            var expanded = try self.expandArgs(node.args.items, null, frame, ctx);
            defer expanded.deinit(self.allocator);
            var test_node: nodes.TestExpr = .{ .base = node.base, .node = node.node, .name = node.name, .args = expanded.args };
            return self.visitTest(&test_node, frame, ctx);
        }
        // Check timeout before test execution
        try self.checkTimeout();

        // Debug trace: log test entry
        const test_timer: ?time.Timer = if (self.debug_trace) .start() else null;
        if (self.debug_trace) {
            std.debug.print("[TEST] {s} args={d} ENTER\n", .{ node.name, node.args.items.len });
        }

        // `is defined` and `is undefined` must be able to inspect a missing
        // name even under StrictUndefined; normal name evaluation raises.
        var val = try self.visitTestSubject(node, frame, ctx);
        defer val.deinit(self.allocator);
        if (stats.active) |record| {
            const op_name = try std.mem.concat(self.allocator, u8, &.{ "test_is_", node.name });
            defer self.allocator.free(op_name);
            try record.markUsed(val);
            try record.addOp(val, op_name);
        }

        // Evaluate test arguments
        var args = std.ArrayList(value_mod.Value).empty;
        defer {
            for (args.items) |*arg| {
                arg.deinit(self.allocator);
            }
            args.deinit(self.allocator);
        }
        try args.ensureTotalCapacity(self.allocator, node.args.items.len);

        for (node.args.items) |*arg_expr| {
            const arg_val = try self.visitExpression(arg_expr, frame, ctx);
            args.appendAssumeCapacity(arg_val);
        }

        // llama.cpp's `test_is_divisibleby` (value.cpp:506 @171527522): two
        // integers, and a zero divisor raises rather than answering false
        if (self.environment.llama_cpp_semantics and std.mem.eql(u8, node.name, "divisibleby")) {
            return value_pool.getBool(try tests_mod.BuiltinTests.divisiblebyLlama(val, args.items));
        }

        // Look up test function from environment
        const test_func = self.environment.getTest(node.name) orelse {
            if (self.debug_trace) {
                std.debug.print("[TEST] {s} ERROR: test not found\n", .{node.name});
            }
            return exceptions.TemplateError.RuntimeError;
        };

        // Check if async should be used
        const use_async = self.environment.enable_async and test_func.is_async;

        // Determine which arguments to pass based on pass_arg setting
        const env_to_pass = switch (test_func.pass_arg) {
            .environment => self.environment,
            else => null,
        };
        const ctx_to_pass = switch (test_func.pass_arg) {
            .context => ctx,
            else => ctx, // Always pass context for now
        };

        // Call test function (async or sync)
        const result = if (use_async) blk: {
            // Use async test function if available
            if (test_func.async_func) |async_func| {
                // In Zig, async functions return async frames that must be awaited
                // For now, we'll call the async function directly
                // In a full async implementation, this would be awaited
                break :blk async_func(val, args.items, ctx_to_pass, env_to_pass);
            } else {
                // Fall back to sync function if async not available
                break :blk test_func.func(val, args.items, ctx_to_pass, env_to_pass);
            }
        } else test_func.func(val, args.items, ctx_to_pass, env_to_pass);

        // Debug trace: log test exit with timing
        if (self.debug_trace) {
            const test_elapsed = test_timer.?.elapsedMs();
            std.debug.print("[TEST] {s} result={} EXIT ({d}ms)\n", .{ node.name, result, test_elapsed });
        }

        return value_pool.getBool(result);
    }

    /// Evaluates a conditional expression (`x if y else z`); only the chosen
    /// branch runs.
    ///
    /// - `node`: Conditional expression.
    /// - `frame`: Scope it evaluates in.
    /// - `ctx`: Render context.
    /// - Returns: The chosen branch's value, owned by the caller.
    pub fn visitCondExpr(self: *Self, node: *nodes.CondExpr, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        // Evaluate condition
        var condition_val = try self.visitExpression(&node.condition, frame, ctx);
        defer condition_val.deinit(self.allocator);

        // Return true branch if condition is truthy, else false branch
        if (try condition_val.isTruthy()) {
            return try self.visitExpression(&node.true_expr, frame, ctx);
        } else {
            return try self.visitExpression(&node.false_expr, frame, ctx);
        }
    }

    /// Signals `{% continue %}` to the enclosing loop.
    ///
    /// - `node`: Unused.
    /// - `frame`: Scope checked for an enclosing loop.
    /// - `ctx`: Unused.
    /// - Returns: Never succeeds: `error.ContinueError` inside a loop, which the
    ///   loop catches, else `error.RuntimeError`.
    pub fn visitContinue(_: *Self, node: *nodes.ContinueStmt, frame: *Frame, ctx: *context.Context) ![]const u8 {
        _ = node;
        _ = ctx;

        // Check if we're in a loop (either old-style or optimized)
        if (frame.loop == null and frame.getOptLoop() == null) {
            return exceptions.TemplateError.RuntimeError;
        }

        // Throw continue error to be caught by loop handler
        return exceptions.TemplateError.ContinueError;
    }

    /// Signals `{% break %}` to the enclosing loop.
    ///
    /// - `node`: Unused.
    /// - `frame`: Scope checked for an enclosing loop.
    /// - `ctx`: Unused.
    /// - Returns: Never succeeds: `error.BreakError` inside a loop, which the
    ///   loop catches, else `error.RuntimeError`.
    pub fn visitBreak(_: *Self, node: *nodes.BreakStmt, frame: *Frame, ctx: *context.Context) ![]const u8 {
        _ = node;
        _ = ctx;

        // Check if we're in a loop (either old-style or optimized)
        if (frame.loop == null and frame.getOptLoop() == null) {
            return exceptions.TemplateError.RuntimeError;
        }

        // Throw break error to be caught by loop handler
        return exceptions.TemplateError.BreakError;
    }

    /// Evaluates a unary expression: `+`, `-`, `~` (bitwise not), or `not`.
    ///
    /// `-` on a non-number tries a float conversion before failing.
    ///
    /// - `node`: Unary expression.
    /// - `frame`: Scope it evaluates in.
    /// - `ctx`: Render context.
    /// - Returns: The result, owned by the caller; fails with `error.TypeError`
    ///   on an operand the operator cannot take.
    pub fn visitUnaryExpr(self: *Self, node: *nodes.UnaryExpr, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        // Create a mutable copy to avoid const issues
        var node_expr = node.node;
        var expr_val = try self.visitExpression(&node_expr, frame, ctx);
        if (self.environment.llama_cpp_semantics and (node.op == .ADD or node.op == .SUB)) {
            // llama.cpp's unary_expression (common/jinja/runtime.cpp, v0.5.0):
            // an integer or a float, nothing else -- not a boolean, not a
            // numeric string
            switch (expr_val) {
                .integer => |i| return if (node.op == .SUB) value_mod.Value{ .integer = -%i } else expr_val,
                .float => |f| return if (node.op == .SUB) value_mod.Value{ .float = -f } else expr_val,
                else => {
                    expr_val.deinit(self.allocator);
                    return exceptions.TemplateError.TypeError;
                },
            }
        }
        defer expr_val.deinit(self.allocator);
        return switch (node.op) {
            .ADD => expr_val, // Unary plus - no change
            .SUB => try self.evalUnarySub(expr_val),
            .TILDE => try self.evalUnaryTilde(expr_val),
            .NOT => try self.evalUnaryNot(expr_val),
            else => expr_val,
        };
    }

    /// Evaluates a string literal.
    ///
    /// - `node`: Literal node.
    /// - Returns: A copy of the string, owned by the caller.
    pub fn visitStringLiteral(self: *Self, node: *nodes.StringLiteral, _: *Frame, _: *context.Context) !value_mod.Value {
        return value_mod.Value{ .string = try self.allocator.dupe(u8, node.value) };
    }

    /// Evaluates an integer literal.
    ///
    /// - `node`: Literal node.
    /// - Returns: The integer; never fails.
    pub fn visitIntegerLiteral(_: *Self, node: *nodes.IntegerLiteral, _: *Frame, _: *context.Context) !value_mod.Value {
        return value_mod.Value{ .integer = node.value };
    }

    /// Evaluates a float literal.
    ///
    /// - `node`: Literal node.
    /// - Returns: The float; never fails.
    pub fn visitFloatLiteral(_: *Self, node: *nodes.FloatLiteral, _: *Frame, _: *context.Context) !value_mod.Value {
        return value_mod.Value{ .float = node.value };
    }

    /// Evaluates a boolean literal.
    ///
    /// - `node`: Literal node.
    /// - Returns: The pooled boolean; never fails.
    pub fn visitBooleanLiteral(_: *Self, node: *nodes.BooleanLiteral, _: *Frame, _: *context.Context) !value_mod.Value {
        return value_pool.getBool(node.value);
    }

    /// Evaluates `none`.
    ///
    /// - Returns: Null; never fails.
    pub fn visitNullLiteral(_: *Self, _: *nodes.NullLiteral, _: *Frame, _: *context.Context) !value_mod.Value {
        return value_mod.Value{ .null = {} };
    }

    /// Evaluates a dict literal; keys are converted to strings.
    ///
    /// Builds a dict in source order; a repeated key keeps its first
    /// position and its last value, as a Python dict does.
    ///
    /// - `node`: Literal node.
    /// - `frame`: Scope the entries evaluate in.
    /// - `ctx`: Render context.
    /// - Returns: The dict, owned by the caller.
    pub fn visitDictLiteral(self: *Self, node: *nodes.DictLiteral, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        const dict_ptr = try self.allocator.create(value_mod.Dict);
        dict_ptr.* = value_mod.Dict.init(self.allocator);
        errdefer dict_ptr.deinit(self.allocator);

        for (node.keys.items, node.values.items) |*key_expr, *val_expr| {
            var key_val = try self.visitExpression(key_expr, frame, ctx);
            defer key_val.deinit(self.allocator);
            const key = try key_val.toString(self.allocator);
            defer self.allocator.free(key);
            var val = try self.visitExpression(val_expr, frame, ctx);
            errdefer val.deinit(self.allocator);
            try dict_ptr.set(key, val);
            // llama.cpp keeps a float key a float, which `tojson` writes as one.
            if (self.environment.llama_cpp_semantics and key_val == .float) try dict_ptr.setFloatKey(key, key_val.float);
            if (self.environment.llama_cpp_semantics and key_val == .integer) try dict_ptr.setIntKey(key, key_val.integer);
        }
        return value_mod.Value{ .dict = dict_ptr };
    }

    /// Evaluates a list literal.
    ///
    /// - `node`: Literal node.
    /// - `frame`: Scope the elements evaluate in.
    /// - `ctx`: Render context.
    /// - Returns: The list, owned by the caller.
    pub fn visitListLiteral(self: *Self, node: *nodes.ListLiteral, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        const list_ptr = try self.allocator.create(value_mod.List);
        list_ptr.* = value_mod.List.init(self.allocator);
        errdefer list_ptr.deinit(self.allocator);
        try list_ptr.items.ensureTotalCapacity(self.allocator, node.elements.items.len);

        for (node.elements.items) |*elem| {
            const val = try self.visitExpression(elem, frame, ctx);
            list_ptr.items.appendAssumeCapacity(val);
        }

        return value_mod.Value{ .list = list_ptr };
    }

    /// Pushes a frame onto the stack and makes it current.
    ///
    /// - `frame`: Frame to push, borrowed; it must outlive its time on the stack.
    /// - Returns: Nothing; fails only on allocation.
    pub fn pushFrame(self: *Self, frame: *Frame) !void {
        try self.frames.append(self.allocator, frame);
        self.current_frame = frame;
    }

    /// Pops the current frame and makes the one beneath it current.
    pub fn popFrame(self: *Self) void {
        _ = self.frames.popOrNull();
        self.current_frame = if (self.frames.items.len > 0) self.frames.items[self.frames.items.len - 1] else null;
    }

    // Binary expression semantics live in semantics.zig so AST, bytecode, and
    // optimizer paths cannot drift.
    // Unary expression evaluation methods
    fn evalUnarySub(_: *Self, val: value_mod.Value) !value_mod.Value {
        return semantics.negate(val);
    }

    fn evalUnaryTilde(_: *Self, val: value_mod.Value) !value_mod.Value {
        const int_val = val.toInteger();
        if (int_val) |i| {
            return value_mod.Value{ .integer = ~i };
        }
        return exceptions.TemplateError.TypeError;
    }

    fn evalUnaryNot(_: *Self, val: value_mod.Value) !value_mod.Value {
        return value_pool.getBool(!(try val.isTruthy()));
    }

    fn primaryLoopTargetName(target: nodes.Expression) ?[]const u8 {
        return switch (target) {
            .name => |name| name.name,
            .list_literal => |targets| if (targets.elements.items.len > 0 and targets.elements.items[0] == .name)
                targets.elements.items[0].name.name
            else
                null,
            else => null,
        };
    }

    fn bindLoopTarget(self: *Self, target: nodes.Expression, item: value_mod.Value, frame: *Frame) !void {
        switch (target) {
            .name => |name| try frame.set(name.name, try item.deepCopy(self.allocator)),
            .list_literal => |targets| {
                if (item != .list or item.list.items.items.len != targets.elements.items.len) {
                    return exceptions.TemplateError.RuntimeError;
                }
                for (targets.elements.items, item.list.items.items) |target_expr, target_value| {
                    if (target_expr != .name) return exceptions.TemplateError.RuntimeError;
                    try frame.set(target_expr.name.name, try target_value.deepCopy(self.allocator));
                }
            },
            else => return exceptions.TemplateError.RuntimeError,
        }
    }

    /// Renders a `for` loop, or its `else` body when there is nothing to iterate.
    ///
    /// A `for ... if` filter runs first, over every item. The AST timeout is
    /// checked once per iteration.
    ///
    /// OPTIMIZED: Phase 1 - zero-allocation per iteration. Uses
    /// OptimizedLoopContext instead of a Dict per iteration, references items
    /// directly instead of deep copying per iteration, and creates no derived
    /// context.
    ///
    /// - `node`: Loop statement.
    /// - `frame`: Enclosing scope.
    /// - `ctx`: Render context.
    /// - Returns: The rendered text, owned by the caller; fails with
    ///   `error.RuntimeError` when a destructuring target does not match an item,
    ///   or `error.TimeoutError` past the AST timeout.
    pub fn visitFor(self: *Self, node: *nodes.For, frame: *Frame, ctx: *context.Context) ![]const u8 {
        // Evaluate iterable expression
        var iter_val = try self.visitExpression(&node.iter, frame, ctx);
        defer iter_val.deinit(self.allocator);
        try stats.Stats.activeOp(iter_val, "array_access");
        if (iter_val == .dict) try stats.Stats.activeOp(iter_val, "object_access");
        // llama.cpp iterates a list, a mapping or a string, a string by its
        // bytes, each a new string without marks (v1.1.1, runtime.cpp:559
        // @1579b0254); an undefined is empty, anything else -- none, a number
        // -- an error.
        if (self.environment.llama_cpp_semantics and iter_val != .list and iter_val != .dict and iter_val != .undefined and !isLlamaString(iter_val)) {
            return exceptions.TemplateError.RuntimeError;
        }
        if (self.environment.llama_cpp_semantics and iter_val == .markup) {
            const text = try self.allocator.dupe(u8, llamaStringText(iter_val));
            iter_val.deinit(self.allocator);
            iter_val = .{ .string = text };
        }

        const source_items = try semantics.collectIterationItems(self.allocator, iter_val);
        defer source_items.deinit(self.allocator);

        const items = if (node.test_expr) |*test_expr| filtered: {
            const filtered_items = try self.allocator.create(value_mod.List);
            filtered_items.* = value_mod.List.init(self.allocator);
            errdefer filtered_items.deinit(self.allocator);
            try filtered_items.items.ensureTotalCapacity(self.allocator, source_items.items.items.len);

            var filter_frame = Frame.init("for_filter", frame, self.allocator);
            defer filter_frame.deinit();
            for (source_items.items.items) |item| {
                try self.bindLoopTarget(node.target, item, &filter_frame);
                var keep = try self.visitExpression(test_expr, &filter_frame, ctx);
                defer keep.deinit(self.allocator);
                if (try keep.isTruthy()) filtered_items.items.appendAssumeCapacity(try item.deepCopy(self.allocator));
            }
            break :filtered filtered_items;
        } else source_items;
        defer if (items != source_items) items.deinit(self.allocator);

        // Handle empty iterable - execute else clause
        if (items.items.items.len == 0) {
            var output = std.ArrayList(u8).empty;
            defer output.deinit(self.allocator);

            for (node.else_body.items) |stmt| {
                const stmt_output = try self.visitStatement(stmt, frame, ctx);
                defer self.allocator.free(stmt_output);
                try output.appendSlice(self.allocator, stmt_output);
            }
            return try output.toOwnedSlice(self.allocator);
        }

        // Extract target variable name from Expression
        const target_name = primaryLoopTargetName(node.target) orelse return exceptions.TemplateError.RuntimeError;

        // OPTIMIZATION: Create OptimizedLoopContext ONCE (stack-allocated)
        // This replaces the per-iteration Dict creation
        var opt_loop = OptimizedLoopContext.init(
            items.items.items,
            target_name,
            frame.getOptLoop(), // Parent loop for depth tracking
        );

        // Create new frame for loop (minimal - just for scoping)
        var loop_frame = Frame.init("for_loop", frame, self.allocator);
        defer loop_frame.deinit();

        // OPTIMIZATION: Set opt_loop pointer instead of creating Dict per iteration
        loop_frame.opt_loop = &opt_loop;

        var output = std.ArrayList(u8).empty;
        defer output.deinit(self.allocator);

        // Execute loop body
        // NOTE: We still deep copy the loop variable per iteration for now
        // The main optimization is avoiding Dict creation for loop.index etc.
        while (opt_loop.hasMore()) {
            // Check timeout at each iteration to detect infinite loops
            try self.checkTimeout();

            // llama.cpp runs each iteration in its own scope (`for_statement`'s
            // `loop_scope`, runtime.cpp, v0.7.0): a `set` in the body reaches
            // neither the next iteration nor the code after the loop. Jinja2's
            // loop frame is one for the whole loop.
            var iteration_frame = Frame.init("for_iteration", &loop_frame, self.allocator);
            defer iteration_frame.deinit();
            const body_frame = if (self.environment.llama_cpp_semantics) &iteration_frame else &loop_frame;

            // Set loop variable (deep copy - still needed for proper ownership)
            const current_item = opt_loop.getCurrentItem();
            try self.bindLoopTarget(node.target, current_item, body_frame);

            // Execute body statements
            var should_break = false;
            var should_continue = false;

            for (node.body.items) |stmt| {
                // Pass original ctx - no derived context needed
                // loop.* attributes are resolved via frame.opt_loop in visitGetattr
                const stmt_output = self.visitStatement(stmt, body_frame, ctx) catch |err| {
                    if (err == exceptions.TemplateError.ContinueError) {
                        should_continue = true;
                        break;
                    } else if (err == exceptions.TemplateError.BreakError) {
                        should_break = true;
                        break;
                    } else {
                        return err;
                    }
                };
                defer self.allocator.free(stmt_output);

                try output.appendSlice(self.allocator, stmt_output);
            }

            if (should_break) {
                break; // Break out of loop
            }

            // Advance to next iteration - O(1), no allocation
            opt_loop.advance();

            if (should_continue) {
                continue; // Continue to next iteration
            }
        }

        // Note: else clause is handled at the start (early return for empty iterable)
        // Note: No cleanup needed - OptimizedLoopContext is stack-allocated and doesn't
        // allocate previtem/nextitem (it references items array directly)

        return try output.toOwnedSlice(self.allocator);
    }

    /// Renders the first `if`/`elif` branch whose condition is truthy, else the
    /// `else` body.
    ///
    /// - `node`: Conditional statement.
    /// - `frame`: Scope it runs in.
    /// - `ctx`: Render context.
    /// - Returns: The rendered text, owned by the caller.
    pub fn visitIf(self: *Self, node: *nodes.If, frame: *Frame, ctx: *context.Context) ![]const u8 {
        // Evaluate condition
        var condition_val = try self.visitExpression(&node.condition, frame, ctx);
        defer condition_val.deinit(self.allocator);

        var output = std.ArrayList(u8).empty;
        defer output.deinit(self.allocator);

        // Check if condition is truthy
        if (try condition_val.isTruthy()) {
            // Execute if body
            for (node.body.items) |stmt| {
                const stmt_output = try self.visitStatement(stmt, frame, ctx);
                defer self.allocator.free(stmt_output);
                try output.appendSlice(self.allocator, stmt_output);
            }
            return try output.toOwnedSlice(self.allocator);
        }

        // Check elif conditions
        for (node.elif_conditions.items, 0..) |elif_condition, i| {
            var elif_val = try self.visitExpression(@constCast(&elif_condition), frame, ctx);
            defer elif_val.deinit(self.allocator);

            if (try elif_val.isTruthy()) {
                // Execute elif body
                if (i < node.elif_bodies.items.len) {
                    for (node.elif_bodies.items[i].items) |stmt| {
                        const stmt_output = try self.visitStatement(stmt, frame, ctx);
                        defer self.allocator.free(stmt_output);
                        try output.appendSlice(self.allocator, stmt_output);
                    }
                }
                return try output.toOwnedSlice(self.allocator);
            }
        }

        // Execute else body if present
        for (node.else_body.items) |stmt| {
            const stmt_output = try self.visitStatement(stmt, frame, ctx);
            defer self.allocator.free(stmt_output);
            try output.appendSlice(self.allocator, stmt_output);
        }

        return try output.toOwnedSlice(self.allocator);
    }
    fn callAttributeSpecial(self: *Self, node: *nodes.CallExpr, frame: *Frame, ctx: *context.Context) !?value_mod.Value {
        if (node.func != .getattr) return null;
        const attribute = node.func.getattr;
        if (attribute.node == .name and std.mem.eql(u8, attribute.node.name.name, "loop")) {
            if (std.mem.eql(u8, attribute.attr, "cycle")) return try self.evaluateLoopCycle(node, frame, ctx);
            if (std.mem.eql(u8, attribute.attr, "changed")) return try self.evaluateLoopChanged(node, frame, ctx);
        }
        if (attribute.node == .name) {
            if (ctx.getImportedModule(attribute.node.name.name)) |module_handle| {
                const module: *runtime_types.TemplateModule = @ptrCast(@alignCast(module_handle));
                if (module.getMacro(attribute.attr)) |macro_handle| {
                    const macro: *nodes.Macro = @ptrCast(@alignCast(macro_handle));
                    return try self.renderedToValue(try self.callMacro(macro, node.args.items, node.kwargs, frame, ctx, null));
                }
            }
        }

        if (try self.callMethod(node, attribute, frame, ctx)) |result| return result;
        return try self.callMethodAsFilter(node, attribute, frame, ctx);
    }

    /// Python-style methods: `s.strip()`, `d.get(k)`, `l.append(x)`; see
    /// methods.zig. Null when the receiver has no such method there.
    fn callMethod(self: *Self, node: *nodes.CallExpr, attribute: *nodes.Getattr, frame: *Frame, ctx: *context.Context) !?value_mod.Value {
        var args = std.ArrayList(value_mod.Value).empty;
        defer {
            for (args.items) |*argument| argument.deinit(self.allocator);
            args.deinit(self.allocator);
        }
        for (node.args.items) |*argument| {
            try args.append(self.allocator, try self.visitExpression(argument, frame, ctx));
        }
        var kwargs = std.StringHashMap(value_mod.Value).init(self.allocator);
        defer {
            var iterator = kwargs.iterator();
            while (iterator.next()) |entry| entry.value_ptr.*.deinit(self.allocator);
            kwargs.deinit();
        }
        var kw_iterator = node.kwargs.iterator();
        while (kw_iterator.next()) |entry| {
            var expression = entry.value_ptr.*;
            try kwargs.put(entry.key_ptr.*, try self.visitExpression(&expression, frame, ctx));
        }
        const call_args: methods.Args = .{ .pos = args.items, .kw = &kwargs };

        // A mutating method changes the stored list, which a read would only copy.
        if (std.mem.eql(u8, attribute.attr, "append") or std.mem.eql(u8, attribute.attr, "pop")) {
            if (try self.resolveStored(&attribute.node, frame, ctx)) |stored| {
                try stats.Stats.activeOp(stored, attribute.attr);
                if (stored == .list) {
                    const result = try methods.Methods.callList(self.allocator, stored.list, attribute.attr, call_args);
                    // llama.cpp's append returns the list it appended to (value.cpp:1242 @b1b770d90)
                    if (self.environment.llama_cpp_semantics and std.mem.eql(u8, attribute.attr, "append")) {
                        if (result) |r| r.deinit(self.allocator);
                        return try stored.deepCopy(self.allocator);
                    }
                    return result;
                }
            }
        }

        var object = try self.visitExpression(&attribute.node, frame, ctx);
        defer object.deinit(self.allocator);
        try stats.Stats.activeOp(object, attribute.attr);
        // llama.cpp calls only a builtin of the receiver's type; any other
        // attribute is undefined there, and calling it raises.
        if (self.environment.llama_cpp_semantics and object != .custom and !llama_repr.LlamaRepr.hasBuiltin(object, attribute.attr) and !(object == .dict and object.dict.get(attribute.attr) != null)) {
            return exceptions.TemplateError.RuntimeError;
        }
        // a `caller` kept in a mapping or namespace: `{% set ns.f = caller %}{{ ns.f() }}`
        if (self.environment.llama_cpp_semantics and object == .dict and (object.dict.shared or !llama_repr.LlamaRepr.hasBuiltin(object, attribute.attr))) {
            if (object.dict.get(attribute.attr)) |member| if (callerText(member)) |text| return try self.callCaller(text);
        }
        // a namespace has no methods: `ns.items` is the attribute, and it cannot be called
        if (self.environment.llama_cpp_semantics and object == .dict and object.dict.shared) {
            return exceptions.TemplateError.RuntimeError;
        }
        // v0.9.0: a builtin checks its own arguments, however it is reached
        if (self.environment.llama_cpp_semantics and !llama_repr.LlamaRepr.builtinArgsOk(object, attribute.attr, args.items.len, &kwargs)) {
            return exceptions.TemplateError.RuntimeError;
        }
        return switch (object) {
            .string => |str| try methods.Methods.callString(self.allocator, str, attribute.attr, call_args),
            .dict => |dict| try methods.Methods.callDict(self.allocator, dict, attribute.attr, call_args),
            else => null,
        };
    }

    /// The value an expression names where it is stored, not a copy: a
    /// variable, or a dict entry or list item reached from one. Null for
    /// anything else.
    fn resolveStored(self: *Self, expr: *nodes.Expression, frame: *Frame, ctx: *context.Context) !?value_mod.Value {
        switch (expr.*) {
            .name => |name| {
                if (frame.resolve(name.name)) |val| return val;
                const val = ctx.resolve(name.name);
                return if (val == .undefined) null else val;
            },
            .getattr => |getattr| {
                const base = try self.resolveStored(&getattr.node, frame, ctx) orelse return null;
                if (base != .dict) return null;
                return base.dict.get(getattr.attr);
            },
            .getitem => |getitem| {
                const base = try self.resolveStored(&getitem.node, frame, ctx) orelse return null;
                var key = try self.visitExpression(&getitem.arg, frame, ctx);
                defer key.deinit(self.allocator);
                switch (base) {
                    .dict => |dict| if (key == .string) return dict.get(key.string),
                    .list => |list| if (key == .integer) {
                        const len: i64 = @intCast(list.items.items.len);
                        const index = if (key.integer < 0) key.integer + len else key.integer;
                        if (index >= 0 and index < len) return list.items.items[@intCast(index)];
                    },
                    else => {},
                }
                return null;
            },
            else => return null,
        }
    }

    /// Method calls on plain values behave like filter application:
    /// 'a,b'.split(',') is 'a,b'|split(','). This mirrors the bytecode VM,
    /// which compiles attribute calls to APPLY_FILTER. Dicts and custom
    /// custom objects are excluded because they may carry real callable
    /// attributes. Dicts use the fallback only for their standard items().
    fn callMethodAsFilter(self: *Self, node: *nodes.CallExpr, attribute: *nodes.Getattr, frame: *Frame, ctx: *context.Context) !?value_mod.Value {
        const filter = self.environment.getFilter(attribute.attr) orelse return null;

        var object = try self.visitExpression(&attribute.node, frame, ctx);
        defer object.deinit(self.allocator);
        if (stats.active != null) try recordFilter(object, attribute.attr, false);
        if (object == .custom) return null;
        if (self.environment.llama_cpp_semantics and !llama_repr.LlamaRepr.hasBuiltin(object, attribute.attr)) return exceptions.TemplateError.RuntimeError;
        if (object == .dict and !std.mem.eql(u8, attribute.attr, "items")) return null;

        var args = std.ArrayList(value_mod.Value).empty;
        defer {
            for (args.items) |*argument| argument.deinit(self.allocator);
            args.deinit(self.allocator);
        }
        try args.ensureTotalCapacity(self.allocator, node.args.items.len);
        for (node.args.items) |*argument| {
            args.appendAssumeCapacity(try self.visitExpression(argument, frame, ctx));
        }

        var kwargs = std.StringHashMap(value_mod.Value).init(self.allocator);
        defer {
            var iterator = kwargs.iterator();
            while (iterator.next()) |entry| entry.value_ptr.*.deinit(self.allocator);
            kwargs.deinit();
        }
        try kwargs.ensureTotalCapacity(@intCast(node.kwargs.count()));
        var iterator = node.kwargs.iterator();
        while (iterator.next()) |entry| {
            var expression = entry.value_ptr.*;
            kwargs.putAssumeCapacity(entry.key_ptr.*, try self.visitExpression(&expression, frame, ctx));
        }

        if (self.environment.llama_cpp_semantics) {
            if (!llama_repr.LlamaRepr.builtinArgsOk(object, attribute.attr, args.items.len, &kwargs)) return exceptions.TemplateError.RuntimeError;
            if (std.mem.eql(u8, attribute.attr, "map") and object == .list and args.items.len > 0) return try self.mapByFilterLlama(object, args.items, &kwargs, ctx);
        }
        return try filter.func(self.allocator, object, args.items, &kwargs, ctx, self.environment);
    }

    fn callNamedSpecial(self: *Self, name: []const u8, node: *nodes.CallExpr, frame: *Frame, ctx: *context.Context) !?value_mod.Value {
        if (std.mem.eql(u8, name, "super")) {
            const block = frame.current_block orelse return exceptions.TemplateError.RuntimeError;
            return try self.renderedToValue(try self.renderBlock(block.name, block, frame, ctx));
        }
        if (std.mem.eql(u8, name, "caller")) {
            const caller = frame.resolve("caller") orelse return exceptions.TemplateError.RuntimeError;
            if (callerText(caller)) |text| return try self.callCaller(text);
            return try caller.deepCopy(self.allocator);
        }
        const macro_handle = ctx.getMacro(name) orelse return null;
        const macro: *nodes.Macro = @ptrCast(@alignCast(macro_handle));
        return try self.renderedToValue(try self.callMacro(macro, node.args.items, node.kwargs, frame, ctx, null));
    }

    /// Calls a filter as a function, `truncate(s, 5)` as `s | truncate(5)`.
    ///
    /// - `filter`: The filter named by the call.
    /// - `node`: The call; its first argument is the filter's input.
    /// - `frame`: Scope the arguments evaluate in.
    /// - `ctx`: Render context.
    /// - Returns: The filter's result, owned by the caller; none when the call
    ///   has no arguments.
    fn callFilterAsFunction(self: *Self, filter: *filters_mod.Filter, node: *nodes.CallExpr, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        var args = std.ArrayList(value_mod.Value).empty;
        defer {
            for (args.items) |*argument| argument.deinit(self.allocator);
            args.deinit(self.allocator);
        }
        try args.ensureTotalCapacity(self.allocator, node.args.items.len);
        for (node.args.items) |*argument| {
            args.appendAssumeCapacity(try self.visitExpression(argument, frame, ctx));
        }

        var kwargs = std.StringHashMap(value_mod.Value).init(self.allocator);
        defer {
            var iterator = kwargs.iterator();
            while (iterator.next()) |entry| entry.value_ptr.*.deinit(self.allocator);
            kwargs.deinit();
        }
        try kwargs.ensureTotalCapacity(@intCast(node.kwargs.count()));
        var iterator = node.kwargs.iterator();
        while (iterator.next()) |entry| {
            var expression = entry.value_ptr.*;
            kwargs.putAssumeCapacity(entry.key_ptr.*, try self.visitExpression(&expression, frame, ctx));
        }

        // the first argument is the filter's input, as the VM's
        // `executeGlobalCall` passes it; with none there is nothing to filter
        if (args.items.len == 0) return .{ .null = {} };
        return filter.func(self.allocator, args.items[0], args.items[1..], &kwargs, ctx, self.environment);
    }

    fn callGlobal(self: *Self, global: value_mod.Value, node: *nodes.CallExpr, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        if (global != .callable) return try global.deepCopy(self.allocator);
        const callable = global.callable;

        var args = std.ArrayList(value_mod.Value).empty;
        defer {
            for (args.items) |*argument| argument.deinit(self.allocator);
            args.deinit(self.allocator);
        }
        try args.ensureTotalCapacity(self.allocator, node.args.items.len + @intFromBool(node.kwargs.count() > 0));
        for (node.args.items) |*argument| {
            args.appendAssumeCapacity(try self.visitExpression(argument, frame, ctx));
        }

        if (node.kwargs.count() > 0) {
            const kwargs = try self.allocator.create(value_mod.Dict);
            kwargs.* = value_mod.Dict.init(self.allocator);
            kwargs.is_kwargs = true;
            errdefer kwargs.deinit(self.allocator);
            try kwargs.map.ensureTotalCapacity(self.allocator, @intCast(node.kwargs.count()));

            var iterator = node.kwargs.iterator();
            while (iterator.next()) |entry| {
                var expression = entry.value_ptr.*;
                try kwargs.set(entry.key_ptr.*, try self.visitExpression(&expression, frame, ctx));
            }
            args.appendAssumeCapacity(.{ .dict = kwargs });
        }

        const function = callable.func orelse {
            const callable_name = callable.name orelse "<anonymous>";
            return .{ .undefined = .{
                .name = try self.allocator.dupe(u8, callable_name),
                .behavior = ctx.environment.undefined_behavior,
            } };
        };
        return function(self.allocator, args.items, ctx, self.environment) catch |err| switch (err) {
            error.RuntimeError, error.UndefinedError, error.InvalidArgument, error.TypeError, error.NotCallable => exceptions.TemplateError.RuntimeError,
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    /// Evaluates a call expression.
    ///
    /// Tries, in order: `loop.cycle`/`loop.changed`, a macro of an imported
    /// module, a method of the receiver, a filter called as a method, then
    /// `super`, `caller` or a macro by name, a filter called as a function, and
    /// finally a global.
    ///
    /// - `node`: Call expression.
    /// - `frame`: Scope it evaluates in.
    /// - `ctx`: Render context.
    /// - Returns: The call's result, owned by the caller; fails with
    ///   `error.RuntimeError` when nothing callable answers to the name and
    ///   `error.SecurityError` when the sandbox forbids the callee.
    pub fn visitCallExpr(self: *Self, node: *nodes.CallExpr, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        if (hasSpread(node.args.items)) {
            var expanded = try self.expandArgs(node.args.items, &node.kwargs, frame, ctx);
            defer expanded.deinit(self.allocator);
            var call: nodes.CallExpr = .{ .base = node.base, .func = node.func, .args = expanded.args, .kwargs = expanded.kwargs };
            return self.visitCallExpr(&call, frame, ctx);
        }
        if (try self.callAttributeSpecial(node, frame, ctx)) |result| return result;
        // Macro names live in the context macro table rather than as ordinary
        // variables. Resolve them before evaluating the callee so strict
        // undefined mode does not reject a valid macro invocation.
        if (node.func == .name) {
            if (try self.callNamedSpecial(node.func.name.name, node, frame, ctx)) |result| return result;
        }

        var function_value = try self.visitExpression(&node.func, frame, ctx);
        defer function_value.deinit(self.allocator);
        // a `caller` kept in a variable: `{% set f = caller %}{{ f() }}`
        if (callerText(function_value)) |text| return try self.callCaller(text);
        if (self.environment.sandboxed) {
            const sandbox_mod = @import("sandbox.zig");
            if (!sandbox_mod.isSafeCallable(function_value)) return exceptions.TemplateError.SecurityError;
        }
        // a macro kept in a variable, as llama.cpp's semantics read one
        // (`visitName`): `{% set f = mm %}{{ f() }}` calls `mm`
        if (function_value == .callable and function_value.callable.callable_type == .macro) {
            if (function_value.callable.name) |macro_name| {
                if (ctx.getMacro(macro_name)) |macro_handle| {
                    const macro: *nodes.Macro = @ptrCast(@alignCast(macro_handle));
                    return try self.renderedToValue(try self.callMacro(macro, node.args.items, node.kwargs, frame, ctx, null));
                }
            }
        }

        var owned_name: ?[]const u8 = null;
        defer if (owned_name) |name| self.allocator.free(name);
        const name = switch (node.func) {
            .name => |function_name| function_name.name,
            else => blk: {
                owned_name = try function_value.toString(self.allocator);
                break :blk owned_name.?;
            },
        };

        if (try self.callNamedSpecial(name, node, frame, ctx)) |result| return result;
        if (self.environment.getFilter(name)) |filter| {
            return try self.callFilterAsFunction(filter, node, frame, ctx);
        }
        if (self.environment.getGlobal(name)) |global| {
            return try self.callGlobal(global, node, frame, ctx);
        }
        // A native function bound as a variable, as llama.cpp's task templates
        // bind `tts_norm_scan` (chat-tts-norm.cpp:860 @b1b770d90): called as
        // a global is. `function_value` is this call's copy, freed above.
        if (function_value == .callable and function_value.callable.func != null) {
            return try self.callGlobal(function_value, node, frame, ctx);
        }
        // llama.cpp evaluates the arguments before the callee
        // (`call_expression`, runtime.cpp:993 @171527522): they are used, as
        // its capability probe sees, and raise first, though nothing is called.
        if (self.environment.llama_cpp_semantics) {
            for (node.args.items) |*argument| {
                const evaluated = try self.visitExpression(argument, frame, ctx);
                evaluated.deinit(self.allocator);
            }
            var kwargs = node.kwargs.iterator();
            while (kwargs.next()) |entry| {
                const evaluated = try self.visitExpression(entry.value_ptr, frame, ctx);
                evaluated.deinit(self.allocator);
            }
        }
        return exceptions.TemplateError.RuntimeError;
    }

    /// Evaluate loop.cycle(args) - return item based on current loop index
    /// Example: loop.cycle('odd', 'even') returns 'odd' for index0=0, 'even' for index0=1, etc.
    fn evaluateLoopCycle(self: *Self, node: *nodes.CallExpr, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        // Get the loop context
        const opt_loop = frame.getOptLoop() orelse {
            return exceptions.TemplateError.RuntimeError; // Not in a loop
        };

        // Need at least one argument
        if (node.args.items.len == 0) {
            return exceptions.TemplateError.TypeError; // No items for cycling given
        }

        // Calculate which item to return based on current loop index
        const idx: usize = @intCast(@mod(opt_loop.index0, @as(i64, @intCast(node.args.items.len))));

        // Evaluate the argument at that index
        var arg_expr = node.args.items[idx];
        return try self.visitExpression(&arg_expr, frame, ctx);
    }

    /// Evaluate loop.changed(value) - return true if value differs from last call
    /// Example: {% if loop.changed(item.category) %}new category{% endif %}
    fn evaluateLoopChanged(self: *Self, node: *nodes.CallExpr, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        // Get the loop context (need mutable access)
        const opt_loop = frame.getOptLoop() orelse {
            return exceptions.TemplateError.RuntimeError; // Not in a loop
        };

        // Evaluate all arguments and compute a hash
        var hash: u64 = 0;
        for (node.args.items) |*arg_expr| {
            var arg_val = try self.visitExpression(arg_expr, frame, ctx);
            defer arg_val.deinit(self.allocator);

            // Simple hash computation based on value
            const val_hash = arg_val.hash();
            hash = hash *% 31 +% val_hash;
        }

        // Check if changed from last call
        const changed = if (opt_loop.last_changed_hash) |last_hash|
            hash != last_hash
        else
            true; // First call always returns true

        // Update the last changed hash
        opt_loop.last_changed_hash = hash;

        return value_mod.Value{ .boolean = changed };
    }

    /// Registers a macro definition in the context.
    ///
    /// - `node`: Macro definition, borrowed by the context.
    /// - `ctx`: Context the macro is registered in.
    /// - Returns: An empty string, owned by the caller.
    pub fn visitMacro(self: *Self, node: *nodes.Macro, _: *Frame, ctx: *context.Context) ![]const u8 {
        // Register macro in context for later use
        try ctx.setMacro(node.name, node);
        // Macros don't produce output when defined
        return try self.allocator.dupe(u8, "");
    }

    /// Renders a macro call statement.
    ///
    /// - `node`: Call statement; a non-name callee is evaluated and its string
    ///   form is the macro name.
    /// - `frame`: Scope arguments evaluate in.
    /// - `ctx`: Render context holding the macros.
    /// - Returns: The macro's output, owned by the caller; fails with
    ///   `error.RuntimeError` for an unknown macro and `error.LimitExceeded`
    ///   past `RenderOptions.max_depth`.
    pub fn visitCall(self: *Self, node: *nodes.Call, frame: *Frame, ctx: *context.Context) ![]const u8 {
        // Extract macro name from expression (should be a name)
        const macro_name = switch (node.macro_expr) {
            .name => |n| n.name,
            else => {
                // Try to evaluate and convert to string
                const macro_expr_val = try self.visitExpression(&node.macro_expr, frame, ctx);
                defer macro_expr_val.deinit(self.allocator);
                const name_str = try macro_expr_val.toString(self.allocator);
                defer self.allocator.free(name_str);
                // Look up macro by name
                const macro_handle = ctx.getMacro(name_str) orelse {
                    return exceptions.TemplateError.RuntimeError;
                };
                const macro: *nodes.Macro = @ptrCast(@alignCast(macro_handle));
                return try self.callMacro(macro, node.args.items, node.kwargs, frame, ctx, null);
            },
        };

        // Look up macro by name
        const macro_handle = ctx.getMacro(macro_name) orelse {
            return exceptions.TemplateError.RuntimeError;
        };
        const macro: *nodes.Macro = @ptrCast(@alignCast(macro_handle));

        return try self.callMacro(macro, node.args.items, node.kwargs, frame, ctx, null);
    }

    /// Reads a namespace attribute (`namespace.attr`) from a context variable.
    ///
    /// - `node`: Namespace reference.
    /// - `ctx`: Context the namespace is resolved in; frames are not searched.
    /// - Returns: A copy of the attribute, owned by the caller; undefined when
    ///   the namespace lacks it; fails with `error.UndefinedError` when the
    ///   namespace is unbound.
    pub fn visitNSRef(self: *Self, node: *nodes.NSRef, _: *Frame, ctx: *context.Context) !value_mod.Value {
        // Resolve namespace from context
        const namespace_val = ctx.resolve(node.name);
        if (namespace_val == .undefined) {
            return exceptions.TemplateError.UndefinedError;
        }
        defer namespace_val.deinit(self.allocator);

        // Get attribute from namespace
        // Namespaces are typically dict-like objects
        if (namespace_val == .dict) {
            if (namespace_val.dict.get(node.attr)) |attr_val| {
                return try attr_val.deepCopy(self.allocator);
            }
        }

        // Return undefined if attribute not found
        const attr_name_copy = try self.allocator.dupe(u8, node.attr);
        return value_mod.Value{ .undefined = value_mod.Undefined{
            .name = attr_name_copy,
            .behavior = ctx.environment.undefined_behavior,
        } };
    }

    /// Rejects a slice outside a subscript.
    ///
    /// Slices are handled in `visitGetitem` through `evaluateSlice`. This
    /// function is called when a slice appears standalone, which is invalid.
    ///
    /// - Returns: Never succeeds; always `error.RuntimeError`.
    pub fn visitSlice(_: *Self, _: *nodes.Slice, _: *Frame, _: *context.Context) !value_mod.Value {
        // Slice expressions should only appear as part of Getitem (obj[start:stop])
        // A standalone slice expression is not valid in Jinja2
        return exceptions.TemplateError.RuntimeError;
    }

    /// Joins the operands of `~` as strings.
    ///
    /// - `node`: Concatenation expression.
    /// - `frame`: Scope the operands evaluate in.
    /// - `ctx`: Render context.
    /// - Returns: The joined string, owned by the caller.
    pub fn visitConcat(self: *Self, node: *nodes.Concat, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        var result = std.ArrayList(u8).empty;
        defer result.deinit(self.allocator);

        // Each piece's own parts are kept when provenance is active (see
        // provenance.zig); a non-string piece is template text, as upstream's
        // `as_string` makes it.
        var values = std.ArrayList(value_mod.Value).empty;
        defer {
            for (values.items) |val| val.deinit(self.allocator);
            values.deinit(self.allocator);
        }
        var pieces = std.ArrayList([]const u8).empty;
        defer pieces.deinit(self.allocator);
        var owned = std.ArrayList([]const u8).empty;
        defer {
            for (owned.items) |str| self.allocator.free(str);
            owned.deinit(self.allocator);
        }

        for (node.nodes.items, 0..) |*expr, i| {
            const val = try self.visitExpression(expr, frame, ctx);
            try values.append(self.allocator, val);
            // llama.cpp's `~` is binary and left-associative, and joins only
            // when one side is a string: after the first pair the left side
            // is one, so only that pair can fail (`none ~ none`, `1 ~ 2`).
            if (self.environment.llama_cpp_semantics and i == 1 and !isLlamaString(values.items[0]) and !isLlamaString(val)) {
                return exceptions.TemplateError.RuntimeError;
            }
            if (val == .string) {
                try pieces.append(self.allocator, val.string);
            } else if (if (self.environment.llama_cpp_semantics) try llamaConcatPiece(self.allocator, val) else null) |str| {
                try owned.append(self.allocator, str);
                try pieces.append(self.allocator, str);
            } else {
                const str = try val.toString(self.allocator);
                try owned.append(self.allocator, str);
                try pieces.append(self.allocator, str);
            }
        }

        if (provenance.active) |record| {
            if (try record.concat(pieces.items)) |joined| return value_mod.Value{ .string = joined };
        }
        for (pieces.items) |piece| try result.appendSlice(self.allocator, piece);
        const result_str = try result.toOwnedSlice(self.allocator);
        return value_mod.Value{ .string = result_str };
    }

    /// Evaluates an environment attribute reference; not implemented.
    ///
    /// - `node`: Reference node.
    /// - Returns: A lenient undefined named after the attribute, owned by the caller.
    pub fn visitEnvironmentAttribute(self: *Self, node: *nodes.EnvironmentAttribute, _: *Frame, _: *context.Context) !value_mod.Value {

        // Get attribute from environment
        // This is typically used by extensions to access environment callbacks
        // For now, return undefined - extensions would handle this
        const name_copy = try self.allocator.dupe(u8, node.name);
        return value_mod.Value{ .undefined = value_mod.Undefined{
            .name = name_copy,
            .behavior = .lenient,
        } };
    }

    /// Evaluates an extension attribute reference; not implemented.
    ///
    /// - `node`: Reference node.
    /// - Returns: A lenient undefined named after the attribute, owned by the caller.
    pub fn visitExtensionAttribute(self: *Self, node: *nodes.ExtensionAttribute, _: *Frame, _: *context.Context) !value_mod.Value {

        // Get attribute from extension bound to environment
        // Extensions would handle this through their own mechanisms
        const name_copy = try self.allocator.dupe(u8, node.name);
        return value_mod.Value{ .undefined = value_mod.Undefined{
            .name = name_copy,
            .behavior = .lenient,
        } };
    }

    /// Resolves an imported name in the context.
    ///
    /// - `node`: Imported name.
    /// - `ctx`: Context it is resolved in.
    /// - Returns: A copy of the value, owned by the caller; fails with
    ///   `error.UndefinedError` when unbound.
    pub fn visitImportedName(self: *Self, node: *nodes.ImportedName, _: *Frame, ctx: *context.Context) !value_mod.Value {

        // Imported names are resolved from context (from import statements)
        // The importname is like "cgi.escape" - we'd resolve it from imports
        // For now, try to resolve from context
        const val = ctx.resolve(node.importname);
        if (val == .undefined) {
            return exceptions.TemplateError.UndefinedError;
        }
        return try val.deepCopy(self.allocator);
    }

    /// Evaluates a compiler-internal name, which templates cannot read.
    ///
    /// - `node`: Internal name.
    /// - Returns: A strict undefined named after it, owned by the caller.
    pub fn visitInternalName(self: *Self, node: *nodes.InternalName, _: *Frame, _: *context.Context) !value_mod.Value {

        // Internal names are compiler-generated and not accessible from templates
        // They're used internally for code generation
        // Return undefined as they shouldn't be evaluated in templates
        const name_copy = try self.allocator.dupe(u8, node.name);
        return value_mod.Value{ .undefined = value_mod.Undefined{
            .name = name_copy,
            .behavior = .strict,
        } };
    }

    /// Evaluates a reference to the current template context.
    ///
    /// - `ctx`: Context to expose.
    /// - Returns: The context as a dict (see `semantics.contextToValue`), owned
    ///   by the caller.
    pub fn visitContextReference(self: *Self, _: *nodes.ContextReference, _: *Frame, ctx: *context.Context) !value_mod.Value {
        return semantics.contextToValue(self.allocator, ctx);
    }

    /// Evaluates a reference to the current context including locals.
    ///
    /// - `node`: Unused.
    /// - `frame`: Scope whose own variables (not its parents') are added.
    /// - `ctx`: Context to expose.
    /// - Returns: The context plus the frame's variables as a dict, owned by the caller.
    pub fn visitDerivedContextReference(self: *Self, node: *nodes.DerivedContextReference, frame: *Frame, ctx: *context.Context) !value_mod.Value {
        _ = node;
        var result = try semantics.contextToValue(self.allocator, ctx);
        errdefer result.deinit(self.allocator);
        var frame_variables = frame.variables.iterator();
        while (frame_variables.next()) |entry| {
            try result.dict.set(entry.key_ptr.*, try entry.value_ptr.*.deepCopy(self.allocator));
        }
        return result;
    }

    /// What a `caller` holds under llama.cpp semantics: the call block's
    /// rendered text, borrowed from the render's arena or the provenance record.
    const CallerBody = struct { text: []const u8 };

    /// The type of a `caller` under llama.cpp semantics; it has no fields or
    /// methods, and only `callerText` reads it.
    const caller_vtable: value_mod.CustomVTable = .{
        .getField = null,
        .getMethod = null,
        .getItem = null,
        .getLength = null,
        .getIterator = null,
        .toString = null,
        .toBool = null,
        .deinit = null,
        .type_name = "caller",
    };

    /// A `caller` value for `text`, which every copy of it shares.
    ///
    /// - `text`: The call block's text; must live as long as the render.
    /// - Returns: The value; its memory is the render arena's.
    fn callerValue(self: *Self, text: []const u8) !value_mod.Value {
        const body = try self.allocator.create(CallerBody);
        body.* = .{ .text = text };
        return .{ .custom = try value_mod.CustomObject.init(self.allocator, body, &caller_vtable, false) };
    }

    /// The text of a `caller` made by `callerValue`.
    ///
    /// - `v`: Any value.
    /// - Returns: The call block's text, borrowed; null for anything else.
    fn callerText(v: value_mod.Value) ?[]const u8 {
        if (v != .custom or v.custom.vtable != &caller_vtable) return null;
        const body: *const CallerBody = @ptrCast(@alignCast(v.custom.ptr));
        return body.text;
    }

    /// Calls a `caller`: its text, keeping its input marks.
    ///
    /// - `text`: What `callerText` returned.
    /// - Returns: The string, owned by the caller.
    fn callCaller(self: *Self, text: []const u8) !value_mod.Value {
        return .{ .string = if (provenance.Provenance.activeOwns(text)) text else try self.allocator.dupe(u8, text) };
    }

    /// Renders `{% call %}`: the body becomes `caller` for the named macro.
    ///
    /// The body is rendered once, before the call, so `caller()` yields fixed text.
    ///
    /// - `node`: Call block.
    /// - `frame`: Scope the body and the arguments evaluate in.
    /// - `ctx`: Render context holding the macros.
    /// - Returns: The macro's output, owned by the caller; fails with
    ///   `error.RuntimeError` for an unknown macro or a non-name callee.
    pub fn visitCallBlock(self: *Self, node: *nodes.CallBlock, frame: *Frame, ctx: *context.Context) ![]const u8 {
        // Extract macro name and arguments from call expression
        const macro_name = switch (node.call_expr) {
            .name => |n| n.name,
            .call_expr => |call| blk: {
                // Extract function name from call expression
                break :blk switch (call.func) {
                    .name => |n| n.name,
                    else => return exceptions.TemplateError.RuntimeError,
                };
            },
            else => return exceptions.TemplateError.RuntimeError,
        };

        // Look up macro
        const macro_handle = ctx.getMacro(macro_name) orelse {
            return exceptions.TemplateError.RuntimeError;
        };
        const macro: *nodes.Macro = @ptrCast(@alignCast(macro_handle));

        // Render call block body to pass as caller
        var caller_body = std.ArrayList(u8).empty;
        defer caller_body.deinit(self.allocator);

        for (node.body.items) |stmt| {
            const stmt_output = try self.visitStatement(stmt, frame, ctx);
            defer self.allocator.free(stmt_output);
            try caller_body.appendSlice(self.allocator, stmt_output);
        }

        const caller_str = try caller_body.toOwnedSlice(self.allocator);
        defer self.allocator.free(caller_str);

        // Create caller value; with provenance active its sentinels become its parts.
        const caller_text = if (provenance.active) |record|
            record.decode(caller_str) catch return exceptions.TemplateError.RuntimeError
        else
            caller_str;
        // Under llama.cpp semantics `caller` is a function that can be kept
        // and called after the block ends (runtime.cpp:814 @171527522): its
        // text outlives this call, in the render's arena.
        const caller_value: value_mod.Value = if (self.environment.llama_cpp_semantics)
            try self.callerValue(if (provenance.Provenance.activeOwns(caller_text)) caller_text else try self.allocator.dupe(u8, caller_text))
        else
            .{ .string = caller_text };

        // Extract args from call_expr if it's a CallExpr
        var args = std.ArrayList(nodes.Expression).empty;
        defer args.deinit(self.allocator);
        var kwargs = std.StringHashMap(nodes.Expression).init(self.allocator);
        defer kwargs.deinit();

        var expanded: ?ExpandedArgs = null;
        defer if (expanded) |*e| e.deinit(self.allocator);
        if (node.call_expr == .call_expr and hasSpread(node.call_expr.call_expr.args.items)) {
            const call = node.call_expr.call_expr;
            expanded = try self.expandArgs(call.args.items, &call.kwargs, frame, ctx);
            return try self.callMacro(macro, expanded.?.args.items, expanded.?.kwargs, frame, ctx, caller_value);
        }
        if (node.call_expr == .call_expr) {
            const call = node.call_expr.call_expr;
            try args.ensureTotalCapacity(self.allocator, call.args.items.len);
            for (call.args.items) |arg| {
                args.appendAssumeCapacity(arg);
            }
            var kw_iter = call.kwargs.iterator();
            while (kw_iter.next()) |entry| {
                try kwargs.put(entry.key_ptr.*, entry.value_ptr.*);
            }
        }

        return try self.callMacro(macro, args.items, kwargs, frame, ctx, caller_value);
    }

    fn bindMacroParameters(self: *Self, macro: *nodes.Macro, args: []nodes.Expression, kwargs: std.StringHashMap(nodes.Expression), source_frame: *Frame, macro_frame: *Frame, ctx: *context.Context, used_kwargs: *std.StringHashMap(void)) !void {
        try used_kwargs.ensureTotalCapacity(@intCast(macro.args.items.len));
        for (macro.args.items, 0..) |macro_arg, index| {
            var argument: ?value_mod.Value = null;
            errdefer if (argument) |value| value.deinit(self.allocator);

            if (index < args.len) argument = try self.visitExpression(&args[index], source_frame, ctx);
            if (kwargs.get(macro_arg.name)) |keyword_expression| {
                if (argument) |value| value.deinit(self.allocator);
                var expression = keyword_expression;
                argument = try self.visitExpression(&expression, source_frame, ctx);
                used_kwargs.putAssumeCapacity(macro_arg.name, {});
            }
            if (argument == null) {
                const default_expression = macro_arg.default_value orelse return exceptions.TemplateError.RuntimeError;
                var expression = default_expression;
                argument = try self.visitExpression(&expression, source_frame, ctx);
            }

            try macro_frame.set(macro_arg.name, argument.?);
            argument = null;
        }
    }

    fn bindMacroVarargs(self: *Self, macro: *nodes.Macro, args: []nodes.Expression, source_frame: *Frame, macro_frame: *Frame, ctx: *context.Context) !void {
        const expected = macro.args.items.len;
        if (!macro.catch_varargs) {
            if (args.len > expected) return exceptions.TemplateError.RuntimeError;
            return;
        }

        const extra_count = if (args.len > expected) args.len - expected else 0;
        const varargs = try self.allocator.create(value_mod.List);
        varargs.* = value_mod.List.init(self.allocator);
        errdefer varargs.deinit(self.allocator);
        try varargs.items.ensureTotalCapacity(self.allocator, extra_count);
        if (args.len > expected) {
            for (args[expected..]) |*expression| {
                varargs.items.appendAssumeCapacity(try self.visitExpression(expression, source_frame, ctx));
            }
        }
        try macro_frame.set("varargs", .{ .list = varargs });
    }

    fn bindMacroKwargs(self: *Self, macro: *nodes.Macro, kwargs: std.StringHashMap(nodes.Expression), used_kwargs: *const std.StringHashMap(void), source_frame: *Frame, macro_frame: *Frame, ctx: *context.Context) !void {
        if (!macro.catch_kwargs) {
            var iterator = kwargs.iterator();
            while (iterator.next()) |entry| {
                if (!used_kwargs.contains(entry.key_ptr.*)) return exceptions.TemplateError.RuntimeError;
            }
            return;
        }

        const extras = try self.allocator.create(value_mod.Dict);
        extras.* = value_mod.Dict.init(self.allocator);
        errdefer extras.deinit(self.allocator);
        try extras.map.ensureTotalCapacity(self.allocator, @intCast(kwargs.count()));
        var iterator = kwargs.iterator();
        while (iterator.next()) |entry| {
            if (used_kwargs.contains(entry.key_ptr.*)) continue;
            try extras.set(entry.key_ptr.*, try self.visitExpression(@constCast(entry.value_ptr), source_frame, ctx));
        }
        try macro_frame.set("kwargs", .{ .dict = extras });
    }

    fn renderStatements(self: *Self, statements: []*nodes.Stmt, frame: *Frame, ctx: *context.Context) ![]const u8 {
        var output = std.ArrayList(u8).empty;
        defer output.deinit(self.allocator);
        for (statements) |statement| {
            const statement_output = try self.visitStatement(statement, frame, ctx);
            defer self.allocator.free(statement_output);
            try output.appendSlice(self.allocator, statement_output);
        }
        return output.toOwnedSlice(self.allocator);
    }

    /// Helper function to call a macro with arguments
    fn callMacro(self: *Self, macro: *nodes.Macro, args: []nodes.Expression, kwargs: std.StringHashMap(nodes.Expression), frame: *Frame, ctx: *context.Context, caller: ?value_mod.Value) ![]const u8 {
        // A macro that calls itself would otherwise recurse until the stack runs out.
        if (ctx.render_options.max_depth) |limit| {
            if (self.macro_depth >= limit) return exceptions.TemplateError.LimitExceeded;
        }
        if (self.environment.llama_cpp_semantics and self.macro_depth >= llama_repr.recursive_limit) {
            return exceptions.TemplateError.LimitExceeded;
        }
        self.macro_depth += 1;
        defer self.macro_depth -= 1;

        var macro_frame = Frame.init("macro", frame, self.allocator);
        defer macro_frame.deinit();
        var used_kwargs = std.StringHashMap(void).init(self.allocator);
        defer used_kwargs.deinit();

        try self.bindMacroParameters(macro, args, kwargs, frame, &macro_frame, ctx, &used_kwargs);
        try self.bindMacroVarargs(macro, args, frame, &macro_frame, ctx);
        try self.bindMacroKwargs(macro, kwargs, &used_kwargs, frame, &macro_frame, ctx);
        if (caller) |caller_value| {
            try macro_frame.set("caller", try caller_value.deepCopy(self.allocator));
        }
        return self.renderStatements(macro.body.items, &macro_frame, ctx);
    }

    /// Assigns a variable in `frame`, or a namespace attribute.
    ///
    /// Supports both simple assignment and namespace attribute assignment
    /// (`{% set ns.attr = val %}`), and a block body as the value.
    ///
    /// - `node`: Set statement.
    /// - `frame`: Scope the variable is bound in.
    /// - `ctx`: Render context, searched for a namespace no frame holds.
    /// - Returns: An empty string, owned by the caller; fails with
    ///   `error.UndefinedError` when the namespace is unbound and
    ///   `error.RuntimeError` when it is not a dict.
    pub fn visitSet(self: *Self, node: *nodes.Set, frame: *Frame, ctx: *context.Context) ![]const u8 {
        var value: value_mod.Value = undefined;

        if (node.body) |*body| {
            // Set block variant - render body to get value
            var body_output = std.ArrayList(u8).empty;
            defer body_output.deinit(self.allocator);

            for (body.items) |stmt| {
                const stmt_output = try self.visitStatement(stmt, frame, ctx);
                defer self.allocator.free(stmt_output);
                try body_output.appendSlice(self.allocator, stmt_output);
            }

            const body_str = try body_output.toOwnedSlice(self.allocator);
            value = try self.renderedToValue(body_str);
        } else {
            // Regular set - evaluate expression
            value = try self.visitExpression(&node.value, frame, ctx);
        }

        // A tuple target, `{% set a, b = expr %}` (llama.cpp's
        // set_statement, runtime.cpp:660 @b1b770d90): a list of as many
        // items, each bound to its name.
        if (node.tuple_targets) |targets| {
            defer value.deinit(self.allocator);
            if (value != .list) return exceptions.TemplateError.RuntimeError;
            const items = value.list.items.items;
            if (items.len != targets.items.len) return exceptions.TemplateError.RuntimeError;
            if (node.tuple_invalid) return exceptions.TemplateError.RuntimeError;
            for (targets.items, items) |target, item| {
                try frame.set(target, try item.deepCopy(self.allocator));
            }
            return try self.allocator.dupe(u8, "");
        }

        // Check if this is namespace attribute assignment ({% set ns.attr = val %})
        if (node.target_attr) |attr| {
            // Namespace attribute assignment
            // 1. Get the namespace dict - walk up frame hierarchy first
            var ns_value: ?Value = null;
            var current_frame: ?*Frame = frame;
            while (current_frame) |f| {
                if (f.variables.get(node.name)) |v| {
                    ns_value = v;
                    break;
                }
                current_frame = f.parent;
            }

            // If not in any frame, try context (for globals)
            if (ns_value == null) {
                const ctx_val = ctx.resolve(node.name);
                if (ctx_val != .undefined) {
                    ns_value = ctx_val;
                }
            }

            if (ns_value) |nv| {
                if (nv == .dict) {
                    // 2. Set the attribute on the namespace dict
                    // The dict is stored by pointer, so modifications affect the original
                    try nv.dict.set(attr, value);
                    // Note: value is moved into the dict, don't deinit it
                } else {
                    // Not a dict/namespace - error
                    value.deinit(self.allocator);
                    return exceptions.TemplateError.RuntimeError;
                }
            } else {
                // Namespace variable not found - error
                value.deinit(self.allocator);
                return exceptions.TemplateError.UndefinedError;
            }
        } else {
            // Simple variable assignment
            // Set variable in frame (deep copy)
            const value_copy = try value.deepCopy(self.allocator);
            defer value.deinit(self.allocator);
            try frame.set(node.name, value_copy);
        }

        // Set statements don't produce output
        return try self.allocator.dupe(u8, "");
    }

    /// Renders a `with` body in a child scope holding its assignments.
    ///
    /// Every value evaluates in the enclosing scope, so one assignment cannot
    /// see another.
    ///
    /// - `node`: With statement.
    /// - `frame`: Enclosing scope.
    /// - `ctx`: Render context.
    /// - Returns: The rendered text, owned by the caller.
    pub fn visitWith(self: *Self, node: *nodes.With, frame: *Frame, ctx: *context.Context) ![]const u8 {
        // Create new frame for with block
        var with_frame = Frame.init("with", frame, self.allocator);
        defer with_frame.deinit();

        // Set variables in with frame (deep copy)
        for (node.targets.items, 0..) |target, i| {
            if (i < node.values.items.len) {
                const value_expr = &node.values.items[i];
                const value_val = try self.visitExpression(value_expr, frame, ctx);
                const value_copy = try value_val.deepCopy(self.allocator);
                defer value_val.deinit(self.allocator);
                try with_frame.set(target, value_copy);
            }
        }

        // Execute body with new frame
        var output = std.ArrayList(u8).empty;
        defer output.deinit(self.allocator);

        for (node.body.items) |stmt| {
            const stmt_output = try self.visitStatement(stmt, &with_frame, ctx);
            defer self.allocator.free(stmt_output);
            try output.appendSlice(self.allocator, stmt_output);
        }

        return try output.toOwnedSlice(self.allocator);
    }

    /// Renders a `{% filter %}` body, then applies the filter to the text.
    ///
    /// - `node`: Filter block.
    /// - `frame`: Scope the body and the filter arguments evaluate in.
    /// - `ctx`: Render context.
    /// - Returns: The filtered text, owned by the caller; fails with
    ///   `error.RuntimeError` for an unknown filter.
    pub fn visitFilterBlock(self: *Self, node: *nodes.FilterBlock, frame: *Frame, ctx: *context.Context) ![]const u8 {
        // Render block body first
        var body_output = std.ArrayList(u8).empty;
        defer body_output.deinit(self.allocator);

        for (node.body.items) |stmt| {
            const stmt_output = try self.visitStatement(stmt, frame, ctx);
            defer self.allocator.free(stmt_output);
            try body_output.appendSlice(self.allocator, stmt_output);
        }

        const body_str = try body_output.toOwnedSlice(self.allocator);
        defer self.allocator.free(body_str);

        // Extract filter name from filter expression
        // The filter_expr should be a FilterExpr or Name
        const filter_name = switch (node.filter_expr) {
            .name => |n| n.name,
            .filter => |f| f.name,
            else => return exceptions.TemplateError.RuntimeError,
        };

        // Get filter from environment
        const filter = self.environment.getFilter(filter_name) orelse {
            return exceptions.TemplateError.RuntimeError;
        };

        // Apply filter to body. With provenance active the body's sentinels
        // become its parts first; see provenance.zig.
        const body_value = value_mod.Value{ .string = if (provenance.active) |record|
            record.decode(body_str) catch return exceptions.TemplateError.RuntimeError
        else
            body_str };
        var filter_args = std.ArrayList(value_mod.Value).empty;
        defer {
            for (filter_args.items) |*arg| {
                arg.deinit(self.allocator);
            }
            filter_args.deinit(self.allocator);
        }

        // Evaluate kwargs
        var filter_kwargs = std.StringHashMap(value_mod.Value).init(self.allocator);
        defer {
            var iter = filter_kwargs.iterator();
            while (iter.next()) |entry| {
                entry.value_ptr.*.deinit(self.allocator);
            }
            filter_kwargs.deinit();
        }

        // Extract filter arguments and kwargs if filter_expr is a FilterExpr
        if (node.filter_expr == .filter) {
            const filter_expr = node.filter_expr.filter;
            try filter_args.ensureTotalCapacity(self.allocator, filter_expr.args.items.len);
            for (filter_expr.args.items) |*arg_expr| {
                const arg_val = try self.visitExpression(arg_expr, frame, ctx);
                filter_args.appendAssumeCapacity(arg_val);
            }
            // Extract kwargs
            try filter_kwargs.ensureTotalCapacity(@intCast(filter_expr.kwargs.count()));
            var kwarg_iter = filter_expr.kwargs.iterator();
            while (kwarg_iter.next()) |entry| {
                var kwarg_expr = entry.value_ptr.*;
                const kwarg_val = try self.visitExpression(&kwarg_expr, frame, ctx);
                filter_kwargs.putAssumeCapacity(entry.key_ptr.*, kwarg_val);
            }
        }

        if (self.environment.llama_cpp_semantics and !llama_repr.LlamaRepr.builtinArgsOk(body_value, llama_repr.LlamaRepr.canonicalFilter(filter_name), filter_args.items.len, &filter_kwargs)) {
            return exceptions.TemplateError.RuntimeError;
        }

        // A marked body's string filters are llama.cpp's builtins; see visitFilter.
        const routed = if (provenance.Provenance.activePartsOf(body_value.string) != null and methods.string_builtins.has(filter_name))
            try methods.Methods.callString(self.allocator, body_value.string, filter_name, .{ .pos = filter_args.items, .kw = &filter_kwargs })
        else
            null;
        const filtered_value = routed orelse try filter.func(
            self.allocator,
            body_value,
            filter_args.items,
            &filter_kwargs,
            ctx,
            self.environment,
        );
        defer filtered_value.deinit(self.allocator);

        if (filtered_value == .string and provenance.active != null) {
            var out = std.ArrayList(u8).empty;
            defer out.deinit(self.allocator);
            try provenance.active.?.encode(&out, self.allocator, filtered_value.string);
            return try out.toOwnedSlice(self.allocator);
        }

        const filtered_str = try filtered_value.toString(self.allocator);
        defer self.allocator.free(filtered_str);

        return try self.allocator.dupe(u8, filtered_str);
    }

    /// Renders an `{% autoescape %}` body with autoescaping forced on or off.
    ///
    /// - `node`: Autoescape statement.
    /// - `frame`: Enclosing scope.
    /// - `ctx`: Render context.
    /// - Returns: The rendered text, owned by the caller.
    pub fn visitAutoescape(self: *Self, node: *nodes.Autoescape, frame: *Frame, ctx: *context.Context) ![]const u8 {
        // Evaluate enabled expression
        const enabled_val = try self.visitExpression(&node.enabled, frame, ctx);
        defer enabled_val.deinit(self.allocator);

        const enabled = try enabled_val.toBoolean();

        // Create new frame with autoescape setting
        var autoescape_frame = Frame.init("autoescape", frame, self.allocator);
        defer autoescape_frame.deinit();
        autoescape_frame.autoescape = enabled;

        // Execute body with autoescape setting
        var output = std.ArrayList(u8).empty;
        defer output.deinit(self.allocator);

        for (node.body.items) |stmt| {
            const stmt_output = try self.visitStatement(stmt, &autoescape_frame, ctx);
            defer self.allocator.free(stmt_output);
            try output.appendSlice(self.allocator, stmt_output);
        }

        return try output.toOwnedSlice(self.allocator);
    }

    /// Loads the parent template and registers every ancestor's blocks.
    ///
    /// - `node`: Extends statement.
    /// - `frame`: Scope the parent name evaluates in.
    /// - `ctx`: Render context the blocks are registered in.
    /// - `current_template`: Template whose `parent` is set to the loaded one.
    /// - Returns: Nothing; fails when the parent cannot be loaded, the load
    ///   cycles, or the chain is too deep.
    pub fn visitExtends(self: *Self, node: *nodes.Extends, frame: *Frame, ctx: *context.Context, current_template: *nodes.Template) !void {
        // Evaluate template name expression
        const template_expr_val = try self.visitExpression(&node.template, frame, ctx);
        defer template_expr_val.deinit(self.allocator);

        // Convert to string
        const template_name_str = try template_expr_val.toString(self.allocator);
        defer self.allocator.free(template_name_str);

        // Load parent template
        var cycle_guard = try self.environment.enterTemplateLoad(template_name_str);
        defer cycle_guard.deinit();
        const parent_template = try self.environment.getTemplate(template_name_str);

        // Set parent on current template
        current_template.parent = parent_template;

        // Recursively process parent template's inheritance chain
        // This ensures all ancestor blocks are registered
        try self.processParentBlocks(parent_template, ctx, 0);
    }

    /// Inheritance chains deeper than this are treated as template errors — the
    /// per-name cycle guard cannot bound depth across distinct template names.
    const max_inheritance_depth: usize = 32;

    /// Recursively process parent template blocks
    /// This handles multi-level inheritance (grandparent -> parent -> child)
    fn processParentBlocks(self: *Self, parent_template: *nodes.Template, ctx: *context.Context, depth: usize) !void {
        if (depth >= max_inheritance_depth) {
            return exceptions.TemplateError.RuntimeError;
        }
        // Register the immediate parent first so super() walks child -> parent
        // -> grandparent rather than skipping a generation.
        try self.registerBlocks(ctx, parent_template.body.items, false, 0);

        // Then process the grandparent inheritance chain.
        for (parent_template.body.items) |stmt| {
            if (stmt.tag == .extends) {
                const extends_stmt: *nodes.Extends = @ptrCast(@alignCast(stmt));
                // Evaluate template name
                var temp_frame = Frame.init("temp", null, self.allocator);
                defer temp_frame.deinit();
                var temp_ctx = try context.Context.init(self.environment, std.StringHashMap(context.Value).init(self.allocator), null, self.allocator);
                defer temp_ctx.deinit();

                const template_expr_val = try self.visitExpression(&extends_stmt.template, &temp_frame, &temp_ctx);
                defer template_expr_val.deinit(self.allocator);

                const template_name_str = try template_expr_val.toString(self.allocator);
                defer self.allocator.free(template_name_str);

                var cycle_guard = try self.environment.enterTemplateLoad(template_name_str);
                defer cycle_guard.deinit();
                const grandparent_template = try self.environment.getTemplate(template_name_str);
                parent_template.parent = grandparent_template;

                // Recursively process grandparent
                try self.processParentBlocks(grandparent_template, ctx, depth + 1);
                break;
            }
        }
    }

    /// Renders a block, choosing the most-derived registered override.
    ///
    /// Blocks can be executed directly or referenced via `super()`.
    ///
    /// - `node`: Block as it appears in the template being rendered.
    /// - `frame`: Scope it runs in.
    /// - `ctx`: Render context holding the block stacks.
    /// - Returns: The rendered text, owned by the caller; fails with
    ///   `error.SyntaxError` when a required block with content is not overridden.
    pub fn visitBlock(self: *Self, node: *nodes.Block, frame: *Frame, ctx: *context.Context) ![]const u8 {
        // Check if block is required but not overridden
        if (node.required) {
            // Required blocks must be overridden by child templates.
            // A required block that only contains whitespace/comments is OK,
            // but if it has actual content (not overridden), it's an error.
            // Check if this is the topmost block in the stack (meaning no child override)
            if (ctx.blocks.get(node.name)) |block_stack| {
                const node_handle: *anyopaque = @ptrCast(node);
                if (block_stack.items.len > 0 and block_stack.items[0] == node_handle) {
                    // This required block is at the top of the stack = not overridden
                    // Check if it has actual content (non-whitespace)
                    if (try self.blockHasContent(node)) {
                        // Required block has content but wasn't overridden - this is an error
                        return exceptions.TemplateError.SyntaxError;
                    }
                }
            }
        }

        const selected = if (ctx.getBlock(node.name)) |handle|
            @as(*nodes.Block, @ptrCast(@alignCast(handle)))
        else
            node;

        return try self.renderSelectedBlock(selected, frame, ctx);
    }

    fn renderSelectedBlock(self: *Self, selected: *nodes.Block, frame: *Frame, ctx: *context.Context) ![]const u8 {
        // Set current block in frame for super() support
        const previous_block = frame.current_block;
        frame.current_block = selected;
        defer frame.current_block = previous_block;

        // Execute block body
        var output = std.ArrayList(u8).empty;
        defer output.deinit(self.allocator);

        for (selected.body.items) |stmt| {
            const stmt_output = try self.visitStatement(stmt, frame, ctx);
            defer self.allocator.free(stmt_output);
            try output.appendSlice(self.allocator, stmt_output);
        }

        return try output.toOwnedSlice(self.allocator);
    }

    /// Helper to check if a block has actual content (non-whitespace/comment)
    /// Required blocks should only contain whitespace/comments when not overridden
    fn blockHasContent(self: *Self, block: *nodes.Block) !bool {
        _ = self;
        for (block.body.items) |stmt| {
            switch (stmt.tag) {
                .comment => {
                    // Comments are OK in required blocks
                    continue;
                },
                .output => {
                    // Check if output is just whitespace
                    const output: *nodes.Output = @ptrCast(@alignCast(stmt));
                    // If it has expression nodes, it's content
                    if (output.nodes.items.len > 0) {
                        return true;
                    }
                    // If plain text is non-whitespace, it's content
                    for (output.content) |c| {
                        if (!std.ascii.isWhitespace(c)) {
                            return true;
                        }
                    }
                },
                else => {
                    // Any other statement type is considered content
                    return true;
                },
            }
        }
        return false;
    }

    /// Renders the block `current_block` overrides, for `super()`.
    ///
    /// - `block_name`: Name of the block.
    /// - `current_block`: Override whose parent block to render.
    /// - `frame`: Scope it runs in.
    /// - `ctx`: Render context holding the block stacks.
    /// - Returns: The rendered content of the next block in the stack, owned by
    ///   the caller; empty when there is none.
    pub fn renderBlock(self: *Self, block_name: []const u8, current_block: *nodes.Block, frame: *Frame, ctx: *context.Context) ![]const u8 {
        // Get the super block (parent block in stack)
        if (ctx.getSuperBlock(block_name, current_block)) |super_block_handle| {
            const super_block: *nodes.Block = @ptrCast(@alignCast(super_block_handle));
            // Render this exact parent block; ordinary visitBlock dispatch would
            // select the child override again and recurse forever.
            return try self.renderSelectedBlock(super_block, frame, ctx);
        }

        // No super block found - return empty string
        // In Jinja2, this would return Undefined, but for now we return empty
        return try self.allocator.dupe(u8, "");
    }

    /// Renders another template in place.
    ///
    /// With context, the included template sees the includer's context as its
    /// parent; without, it gets an empty context. Its frame's parent is
    /// `frame` either way.
    ///
    /// - `node`: Include statement.
    /// - `frame`: Scope the name evaluates in.
    /// - `ctx`: Render context.
    /// - Returns: The included output, owned by the caller; empty for a missing
    ///   template under `ignore missing`; fails otherwise when the template
    ///   cannot be loaded or the load cycles.
    pub fn visitInclude(self: *Self, node: *nodes.Include, frame: *Frame, ctx: *context.Context) ![]const u8 {
        // Evaluate template name expression
        const template_expr_val = try self.visitExpression(&node.template, frame, ctx);
        defer template_expr_val.deinit(self.allocator);

        // Convert to string
        const template_name_str = try template_expr_val.toString(self.allocator);
        defer self.allocator.free(template_name_str);

        // Load included template
        var cycle_guard = try self.environment.enterTemplateLoad(template_name_str);
        defer cycle_guard.deinit();
        const included_template = self.environment.getTemplate(template_name_str) catch |err| {
            if (err == exceptions.TemplateError.TemplateNotFound) {
                if (node.ignore_missing) {
                    // Ignore missing template - return empty string
                    return try self.allocator.dupe(u8, "");
                }
                // Re-raise error if ignore_missing is false
                return err;
            }
            return err;
        };

        // Create context for included template
        var include_ctx: context.Context = undefined;
        if (node.with_context) {
            // Create new context with current context as parent
            // This gives included template access to all variables from current context
            // Use an empty vars map - variables will be resolved from parent context
            const empty_vars = std.StringHashMap(context.Value).init(self.allocator);
            include_ctx = try context.Context.initWithParent(self.environment, empty_vars, template_name_str, ctx, self.allocator);
        } else {
            // Create empty context (no variables passed, no parent)
            const empty_vars = std.StringHashMap(context.Value).init(self.allocator);
            include_ctx = try context.Context.init(self.environment, empty_vars, template_name_str, self.allocator);
        }
        defer include_ctx.deinit();

        // Render the included template
        var include_frame = Frame.init("include", frame, self.allocator);
        defer include_frame.deinit();

        return try self.visitTemplate(included_template, &include_frame, &include_ctx);
    }

    fn createTemplateModule(self: *Self, template: *nodes.Template, ctx: *context.Context, owner_allocator: std.mem.Allocator) !runtime_types.TemplateModule {
        var module_frame = Frame.init("module", null, self.allocator);
        defer module_frame.deinit();

        const body = try self.visitTemplate(template, &module_frame, ctx);
        defer self.allocator.free(body);
        const owned_body = try owner_allocator.dupe(u8, body);
        errdefer owner_allocator.free(owned_body);

        return try runtime_types.TemplateModule.initFromRenderedBody(owner_allocator, template, ctx, owned_body);
    }

    /// Imports a template as a module bound to a name.
    ///
    /// The module is drawn from the context's allocator and lives until the
    /// context is deinitialized.
    ///
    /// - `node`: Import statement.
    /// - `frame`: Scope the name evaluates in.
    /// - `ctx`: Render context the module is stored in.
    /// - Returns: An empty string, owned by the caller; fails when the template
    ///   cannot be loaded or the load cycles.
    pub fn visitImport(self: *Self, node: *nodes.Import, frame: *Frame, ctx: *context.Context) ![]const u8 {
        // Evaluate template name expression
        const template_expr_val = try self.visitExpression(&node.template, frame, ctx);
        defer template_expr_val.deinit(self.allocator);

        // Convert to string
        const template_name_str = try template_expr_val.toString(self.allocator);
        defer self.allocator.free(template_name_str);

        // Load imported template
        var cycle_guard = try self.environment.enterTemplateLoad(template_name_str);
        defer cycle_guard.deinit();
        const imported_template = try self.environment.getTemplate(template_name_str);

        // Create context for imported template
        var import_ctx: context.Context = undefined;
        if (node.with_context) {
            // Create new context with current context as parent
            const empty_vars = std.StringHashMap(context.Value).init(self.allocator);
            import_ctx = try context.Context.initWithParent(self.environment, empty_vars, template_name_str, ctx, self.allocator);
        } else {
            // Create empty context (no variables passed)
            const empty_vars = std.StringHashMap(context.Value).init(self.allocator);
            import_ctx = try context.Context.init(self.environment, empty_vars, template_name_str, self.allocator);
        }
        defer import_ctx.deinit();

        // Create template module
        // The module escapes the render arena through the caller's Context, so it
        // must use the Context allocator and live until Context.deinit().
        const module = try ctx.allocator.create(runtime_types.TemplateModule);
        errdefer ctx.allocator.destroy(module);
        module.* = try self.createTemplateModule(imported_template, &import_ctx, ctx.allocator);

        // Store module in context with target name
        try ctx.setImportedModule(node.target, module);

        // Imports don't produce output
        return try self.allocator.dupe(u8, "");
    }

    /// Imports named macros and variables from a template into the context.
    ///
    /// A name the module lacks is bound as undefined rather than failing.
    ///
    /// - `node`: From-import statement.
    /// - `frame`: Scope the name evaluates in.
    /// - `ctx`: Render context the names are bound in.
    /// - Returns: An empty string, owned by the caller; fails when the template
    ///   cannot be loaded or the load cycles.
    pub fn visitFromImport(self: *Self, node: *nodes.FromImport, frame: *Frame, ctx: *context.Context) ![]const u8 {
        // Evaluate template name expression
        const template_expr_val = try self.visitExpression(&node.template, frame, ctx);
        defer template_expr_val.deinit(self.allocator);

        // Convert to string
        const template_name_str = try template_expr_val.toString(self.allocator);
        defer self.allocator.free(template_name_str);

        // Load imported template
        var cycle_guard = try self.environment.enterTemplateLoad(template_name_str);
        defer cycle_guard.deinit();
        const imported_template = try self.environment.getTemplate(template_name_str);

        // Create context for imported template
        var import_ctx: context.Context = undefined;
        if (node.with_context) {
            // Create new context with current context as parent
            const empty_vars = std.StringHashMap(context.Value).init(self.allocator);
            import_ctx = try context.Context.initWithParent(self.environment, empty_vars, template_name_str, ctx, self.allocator);
        } else {
            // Create empty context (no variables passed)
            const empty_vars = std.StringHashMap(context.Value).init(self.allocator);
            import_ctx = try context.Context.init(self.environment, empty_vars, template_name_str, self.allocator);
        }
        defer import_ctx.deinit();

        // Create template module
        const module = try self.allocator.create(runtime_types.TemplateModule);
        errdefer self.allocator.destroy(module);
        module.* = try self.createTemplateModule(imported_template, &import_ctx, self.allocator);
        defer {
            module.deinit();
            self.allocator.destroy(module);
        }

        // Import specific names from module
        for (node.imports.items) |import_name| {
            // The parser stores import names as "name" or "name as alias"
            // Split on " as " to get original name and alias
            var name_parts = std.mem.splitSequence(u8, import_name, " as ");
            const original_name = name_parts.first();
            const alias_name = name_parts.next();
            const final_name = if (alias_name) |a| a else original_name;

            if (module.getMacro(original_name)) |macro_handle| {
                try ctx.setMacro(final_name, macro_handle);
            } else if (module.get(original_name)) |val| {
                // Copy value and store in context with final name (alias or original)
                const val_copy = try copyValueForImport(ctx.allocator, val);
                errdefer val_copy.deinit(ctx.allocator);

                try ctx.set(final_name, val_copy);
            } else {
                // Name not found in module - create undefined value
                const undefined_val = context.Value{ .undefined = value_mod.Undefined{
                    .name = original_name,
                    .behavior = self.environment.undefined_behavior,
                } };

                try ctx.set(final_name, undefined_val);
            }
        }

        // From imports don't produce output
        return try self.allocator.dupe(u8, "");
    }

    /// Helper to copy a value for import (uses deepCopy)
    fn copyValueForImport(allocator: std.mem.Allocator, val: context.Value) !context.Value {
        return try val.deepCopy(allocator);
    }

    /// Evaluates an expression without producing output.
    ///
    /// This is used by the `do` extension: `{% do expr %}`. The expression is
    /// evaluated for its side effects (e.g., calling functions).
    ///
    /// - `node`: Expression statement.
    /// - `frame`: Scope it evaluates in.
    /// - `ctx`: Render context.
    /// - Returns: An empty string, owned by the caller.
    pub fn visitExprStmt(self: *Self, node: *nodes.ExprStmt, frame: *Frame, ctx: *context.Context) ![]const u8 {
        // Evaluate the expression for its side effects
        var value = try self.visitExpression(@constCast(&node.node), frame, ctx);
        defer value.deinit(self.allocator);

        // Return empty string - do statements don't produce output
        return try self.allocator.dupe(u8, "");
    }

    /// Writes the context variables and the registered filter and test names.
    ///
    /// This is used by the `debug` extension: `{% debug %}`. Only the
    /// innermost context's own variables are listed.
    ///
    /// - `node`: Unused.
    /// - `frame`: Unused.
    /// - `ctx`: Context whose variables are listed.
    /// - Returns: A Python-dict-like dump, owned by the caller.
    pub fn visitDebugStmt(self: *Self, node: *nodes.DebugStmt, frame: *Frame, ctx: *context.Context) ![]const u8 {
        _ = node;
        _ = frame;

        var output = std.ArrayList(u8).empty;
        defer output.deinit(self.allocator);

        // Start output
        try output.appendSlice(self.allocator, "{'context': {");

        // Output context variables
        var first = true;
        var ctx_iter = ctx.vars.iterator();
        while (ctx_iter.next()) |entry| {
            if (!first) {
                try output.appendSlice(self.allocator, ", ");
            }
            first = false;

            try output.appendSlice(self.allocator, "'");
            try output.appendSlice(self.allocator, entry.key_ptr.*);
            try output.appendSlice(self.allocator, "': ");

            // Convert value to string representation
            const val_str = try entry.value_ptr.*.toString(self.allocator);
            defer self.allocator.free(val_str);
            try output.appendSlice(self.allocator, val_str);
        }

        try output.appendSlice(self.allocator, "}, 'filters': [");

        // Output filter names
        first = true;
        var filter_iter = self.environment.filters_map.iterator();
        while (filter_iter.next()) |entry| {
            if (!first) {
                try output.appendSlice(self.allocator, ", ");
            }
            first = false;

            try output.appendSlice(self.allocator, "'");
            try output.appendSlice(self.allocator, entry.key_ptr.*);
            try output.appendSlice(self.allocator, "'");
        }

        try output.appendSlice(self.allocator, "], 'tests': [");

        // Output test names
        first = true;
        var test_iter = self.environment.tests_map.iterator();
        while (test_iter.next()) |entry| {
            if (!first) {
                try output.appendSlice(self.allocator, ", ");
            }
            first = false;

            try output.appendSlice(self.allocator, "'");
            try output.appendSlice(self.allocator, entry.key_ptr.*);
            try output.appendSlice(self.allocator, "'");
        }

        try output.appendSlice(self.allocator, "]}");

        return try output.toOwnedSlice(self.allocator);
    }
};

/// Compiles a template, choosing the render backend.
///
/// Bytecode is generated unless `llama_cpp_semantics` is set or the template
/// uses a statement the VM lacks: `import`, `from import`, `include`,
/// `extends`, `filter`, a non-name or filtered `for`, a block-bodied or
/// attribute `set`.
///
/// - `env`: Environment to compile under.
/// - `template`: Template AST, borrowed; it must outlive the result.
/// - `filename`: Template name; null for a string template.
/// - `allocator`: Allocator the bytecode is drawn from.
/// - Returns: The compiled template; fails only on allocation.
pub fn compile(env: *environment.Environment, template: *nodes.Template, filename: ?[]const u8, allocator: std.mem.Allocator) !CompiledTemplate {
    var compiler = Compiler.init(env, filename, allocator);
    defer compiler.deinit();
    // Check if template uses features not supported by bytecode. llama.cpp's
    // semantics live in the AST visitors (the VM applies only their filter
    // half), so that mode always takes the AST path.
    const use_bytecode = !env.llama_cpp_semantics and !templateHasUnsupportedFeatures(template);
    return try compiler.compile(template, use_bytecode);
}

/// Check if a template uses features not supported by bytecode
fn templateHasUnsupportedFeatures(template: *nodes.Template) bool {
    return statementsHaveUnsupportedFeatures(template.body.items, 0);
}

fn statementsHaveUnsupportedFeatures(statements: []*nodes.Stmt, depth: usize) bool {
    for (statements) |statement| {
        if (stmtHasUnsupportedFeatures(statement, depth)) return true;
    }
    return false;
}

fn ifHasUnsupportedFeatures(statement: *nodes.If, depth: usize) bool {
    if (statementsHaveUnsupportedFeatures(statement.body.items, depth)) return true;
    if (statementsHaveUnsupportedFeatures(statement.else_body.items, depth)) return true;
    for (statement.elif_bodies.items) |body| {
        if (statementsHaveUnsupportedFeatures(body.items, depth)) return true;
    }
    return false;
}

fn stmtHasUnsupportedFeatures(stmt: *nodes.Stmt, depth: usize) bool {
    if (depth >= 256) return true;
    const child_depth = depth + 1;
    return switch (stmt.tag) {
        .import, .from_import, .include, .extends, .filter_block => true,
        .for_loop => blk: {
            const statement: *nodes.For = @ptrCast(@alignCast(stmt));
            break :blk statement.target != .name or statement.test_expr != null or
                statementsHaveUnsupportedFeatures(statement.body.items, child_depth) or
                statementsHaveUnsupportedFeatures(statement.else_body.items, child_depth);
        },
        .if_stmt => ifHasUnsupportedFeatures(@ptrCast(@alignCast(stmt)), child_depth),
        .block => statementsHaveUnsupportedFeatures(
            @as(*nodes.Block, @ptrCast(@alignCast(stmt))).body.items,
            child_depth,
        ),
        .with => statementsHaveUnsupportedFeatures(
            @as(*nodes.With, @ptrCast(@alignCast(stmt))).body.items,
            child_depth,
        ),
        .macro => statementsHaveUnsupportedFeatures(
            @as(*nodes.Macro, @ptrCast(@alignCast(stmt))).body.items,
            child_depth,
        ),
        .set => blk: {
            const statement: *nodes.Set = @ptrCast(@alignCast(stmt));
            break :blk statement.body != null or statement.target_attr != null;
        },
        else => false,
    };
}

/// Compiles a template with bytecode, skipping the unsupported-statement and
/// `llama_cpp_semantics` checks.
///
/// Bytecode is still dropped when the generator meets an expression it cannot
/// lower.
///
/// - `env`: Environment to compile under.
/// - `template`: Template AST, borrowed; it must outlive the result.
/// - `filename`: Template name; null for a string template.
/// - `allocator`: Allocator the bytecode is drawn from.
/// - Returns: The compiled template; fails only on allocation.
pub fn compileWithBytecode(env: *environment.Environment, template: *nodes.Template, filename: ?[]const u8, allocator: std.mem.Allocator) !CompiledTemplate {
    var compiler = Compiler.init(env, filename, allocator);
    defer compiler.deinit();
    return try compiler.compile(template, true);
}
