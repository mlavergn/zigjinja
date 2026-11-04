//! Runtime support types shared by the compiler and high-level runtime API.

const std = @import("std");
const context = @import("context.zig");
const nodes = @import("nodes.zig");
const value = @import("value.zig");

/// The current template as seen through `self` in a template.
///
/// Allows accessing blocks via `self.block_name` syntax.
pub const TemplateReference = struct {
    /// Allocator the owned copy of `name` is drawn from.
    allocator: std.mem.Allocator,
    /// Owned copy of the template name; null for an unnamed template.
    name: ?[]const u8,
    /// Context containing blocks; borrowed.
    ctx: *context.Context,
    /// Template node; borrowed.
    template: *nodes.Template,

    const Self = @This();

    /// Creates a reference to `template` rendering under `ctx`.
    ///
    /// A failed copy of the name is swallowed and leaves `name` null.
    ///
    /// - `allocator`: Allocator the name copy is drawn from.
    /// - `template`: Template being rendered; must outlive the reference.
    /// - `ctx`: Context holding the template's blocks; must outlive the reference.
    /// - `compiler_instance`: Ignored; kept for call-site compatibility.
    /// - Returns: The reference; release it with `deinit`.
    pub fn init(allocator: std.mem.Allocator, template: *nodes.Template, ctx: *context.Context, compiler_instance: anytype) Self {
        _ = compiler_instance;
        const name_copy = if (template.name) |n| allocator.dupe(u8, n) catch null else null;
        return Self{
            .allocator = allocator,
            .name = name_copy,
            .ctx = ctx,
            .template = template,
        };
    }

    /// Frees the owned name copy.
    pub fn deinit(self: *Self) void {
        if (self.name) |name| {
            self.allocator.free(name);
        }
    }

    /// Looks up a block by name (for `self.block_name` syntax).
    ///
    /// - `name`: Block name.
    /// - Returns: The block node, borrowed from the context; null when no such block is registered.
    pub fn getBlock(self: *Self, name: []const u8) ?*nodes.Block {
        const block = self.ctx.getBlock(name) orelse return null;
        return @as(*nodes.Block, @ptrCast(@alignCast(block)));
    }

    /// Refuses to render a block by name (for `self.block_name()` syntax).
    ///
    /// Direct block rendering is owned by compiler.zig. Keeping this method as an
    /// explicit unsupported operation prevents this shared type from depending on
    /// compiler internals and reintroducing an import cycle.
    ///
    /// - `name`: Block name; ignored.
    /// - `frame`: Render frame; ignored.
    /// - Returns: Never succeeds; always fails with `error.UnsupportedBlockRender`.
    pub fn renderBlock(self: *Self, name: []const u8, frame: anytype) ![]const u8 {
        _ = self;
        _ = name;
        _ = frame;
        return error.UnsupportedBlockRender;
    }

    /// Wraps a block as a value (for `self.block_name()` syntax).
    ///
    /// The value is a placeholder dict mapping `name` to the string `<block name>`;
    /// it does not render the block.
    ///
    /// - `name`: Block name; borrowed by the undefined result.
    /// - `allocator`: Allocator the dict and its contents are drawn from.
    /// - Returns: An owned dict when the block exists, otherwise a lenient undefined
    ///   that borrows `name`; fails only on allocation.
    pub fn getBlockAsValue(self: *Self, name: []const u8, allocator: std.mem.Allocator) !context.Value {
        if (self.ctx.getBlock(name)) |_| {
            const block_dict_ptr = try allocator.create(value.Dict);
            errdefer allocator.destroy(block_dict_ptr);
            block_dict_ptr.* = value.Dict.init(allocator);

            const block_ref_val = context.Value{ .string = try allocator.print("<block {s}>", .{name}) };
            try block_dict_ptr.set(name, block_ref_val);

            return context.Value{ .dict = block_dict_ptr };
        }

        return context.Value{ .undefined = value.Undefined{
            .name = name,
            .behavior = .lenient,
        } };
    }
};

/// An imported template, as `import` binds it.
///
/// Exports template variables and macros, and provides access to rendered body.
pub const TemplateModule = struct {
    /// Allocator every owned field is drawn from and freed with.
    allocator: std.mem.Allocator,
    /// Owned copy of the template name; null for an unnamed template.
    name: ?[]const u8,
    /// Rendered body, owned by the module.
    body_stream: []const u8,
    /// Exported variables (macros and variables marked for export); keys and values owned.
    exports: std.StringHashMap(context.Value),
    /// Borrowed macro AST handles keyed by module export name.
    macros: std.StringHashMap(*anyopaque),

    const Self = @This();

    /// Builds a module from a template already rendered under `ctx`.
    ///
    /// Each exported variable that resolves is deep-copied into `exports`; each macro
    /// is exported as the placeholder string `<macro name>` and its AST handle kept
    /// in `macros`.
    ///
    /// - `allocator`: Allocator every owned field is drawn from.
    /// - `template`: Template the body came from; only its name is read.
    /// - `ctx`: Context the template rendered under; read, not retained.
    /// - `body`: Rendered output; ownership passes to the module on success only.
    /// - Returns: The module, released with `deinit`; fails only on allocation.
    pub fn initFromRenderedBody(allocator: std.mem.Allocator, template: *nodes.Template, ctx: *context.Context, body: []const u8) !Self {
        var exports = std.StringHashMap(context.Value).init(allocator);
        errdefer {
            var iter = exports.iterator();
            while (iter.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                entry.value_ptr.*.deinit(allocator);
            }
            exports.deinit();
        }

        var macros = std.StringHashMap(*anyopaque).init(allocator);
        errdefer {
            var iter = macros.keyIterator();
            while (iter.next()) |key| allocator.free(key.*);
            macros.deinit();
        }

        var exported_iter = ctx.exported_vars.iterator();
        while (exported_iter.next()) |entry| {
            const key_copy = try allocator.dupe(u8, entry.key_ptr.*);
            errdefer allocator.free(key_copy);

            const val = ctx.resolve(entry.key_ptr.*);
            if (val != .undefined) {
                const val_copy = try copyValue(allocator, val);
                errdefer val_copy.deinit(allocator);

                try exports.put(key_copy, val_copy);
            }
        }

        var macro_iter = ctx.macros.iterator();
        while (macro_iter.next()) |entry| {
            const key_copy = try allocator.dupe(u8, entry.key_ptr.*);
            const macro_string = allocator.print("<macro {s}>", .{entry.key_ptr.*}) catch |err| {
                allocator.free(key_copy);
                return err;
            };
            const macro_val = context.Value{ .string = macro_string };
            exports.put(key_copy, macro_val) catch |err| {
                allocator.free(key_copy);
                allocator.free(macro_string);
                return err;
            };

            const macro_key = try allocator.dupe(u8, entry.key_ptr.*);
            macros.put(macro_key, entry.value_ptr.*) catch |err| {
                allocator.free(macro_key);
                return err;
            };
        }

        const name_copy = if (template.name) |n| try allocator.dupe(u8, n) else null;
        errdefer if (name_copy) |nc| allocator.free(nc);

        return Self{
            .allocator = allocator,
            .name = name_copy,
            .body_stream = body,
            .exports = exports,
            .macros = macros,
        };
    }

    /// Frees the name, the body, every export and the macro keys; macro handles are borrowed.
    pub fn deinit(self: *Self) void {
        if (self.name) |name| {
            self.allocator.free(name);
        }
        self.allocator.free(self.body_stream);

        var iter = self.exports.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(self.allocator);
        }
        self.exports.deinit();

        var macro_iter = self.macros.keyIterator();
        while (macro_iter.next()) |key| self.allocator.free(key.*);
        self.macros.deinit();
    }

    /// Looks up an exported value by name.
    ///
    /// - `name`: Export name.
    /// - Returns: The value, borrowed from the module; null when not exported.
    pub fn get(self: *Self, name: []const u8) ?context.Value {
        return self.exports.get(name);
    }

    /// Looks up an exported macro's AST handle by name.
    ///
    /// - `name`: Macro name.
    /// - Returns: The borrowed macro node handle, or null when the module defines no such macro.
    pub fn getMacro(self: *Self, name: []const u8) ?*anyopaque {
        return self.macros.get(name);
    }

    /// Copies the rendered body out as a string.
    ///
    /// - `allocator`: Ignored; the copy is drawn from the module's own allocator.
    /// - Returns: A copy of the body, owned by the caller and freed with the module's
    ///   allocator; fails only on allocation.
    pub fn toString(self: *Self, allocator: std.mem.Allocator) ![]const u8 {
        _ = allocator;
        return try self.allocator.dupe(u8, self.body_stream);
    }

    fn copyValue(allocator: std.mem.Allocator, val: context.Value) !context.Value {
        return try val.deepCopy(allocator);
    }
};
