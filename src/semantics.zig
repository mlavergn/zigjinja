//! Shared expression semantics for the AST interpreter, bytecode VM, and optimizer.

const std = @import("std");
const exceptions = @import("exceptions.zig");
const value_mod = @import("value.zig");
const lexer = @import("lexer.zig");

const token_binary_ops = blk: {
    var operations: [@typeInfo(lexer.TokenKind).@"enum".field_names.len]?BinaryOp = @splat(null);
    operations[@backingInt(lexer.TokenKind.ADD)] = .add;
    operations[@backingInt(lexer.TokenKind.SUB)] = .sub;
    operations[@backingInt(lexer.TokenKind.MUL)] = .mul;
    operations[@backingInt(lexer.TokenKind.DIV)] = .div;
    operations[@backingInt(lexer.TokenKind.FLOORDIV)] = .floor_div;
    operations[@backingInt(lexer.TokenKind.MOD)] = .mod;
    operations[@backingInt(lexer.TokenKind.POW)] = .pow;
    operations[@backingInt(lexer.TokenKind.EQ)] = .eq;
    operations[@backingInt(lexer.TokenKind.NE)] = .ne;
    operations[@backingInt(lexer.TokenKind.LT)] = .lt;
    operations[@backingInt(lexer.TokenKind.LTEQ)] = .le;
    operations[@backingInt(lexer.TokenKind.GT)] = .gt;
    operations[@backingInt(lexer.TokenKind.GTEQ)] = .ge;
    operations[@backingInt(lexer.TokenKind.AND)] = .and_op;
    operations[@backingInt(lexer.TokenKind.OR)] = .or_op;
    operations[@backingInt(lexer.TokenKind.IN)] = .in_op;
    break :blk operations;
};

/// Binary operators with shared semantics; the backing integer is the `BIN_OP` operand.
pub const BinaryOp = enum(u4) {
    add,
    sub,
    mul,
    div,
    floor_div,
    mod,
    pow,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    and_op,
    or_op,
    in_op,

    /// Decodes a `BIN_OP` operand.
    ///
    /// - `opcode`: Operand as emitted by the bytecode generator.
    /// - Returns: The operator; null when the operand is out of range.
    pub inline fn fromOpcode(opcode: u32) ?BinaryOp {
        if (opcode > @backingInt(BinaryOp.in_op)) return null;
        return @fromBackingInt(@intCast(opcode));
    }

    /// Maps a lexer token to the binary operator it spells.
    ///
    /// - `kind`: Operator token.
    /// - Returns: The operator; null when the token is not a binary operator.
    pub fn fromTokenKind(kind: lexer.TokenKind) ?BinaryOp {
        return token_binary_ops[@backingInt(kind)];
    }
};

const Value = value_mod.Value;

fn numericPair(left: Value, right: Value) ?struct { left: f64, right: f64 } {
    const left_number = switch (left) {
        .integer => |number| @as(f64, @floatFromInt(number)),
        .float => |number| number,
        else => return null,
    };
    const right_number = switch (right) {
        .integer => |number| @as(f64, @floatFromInt(number)),
        .float => |number| number,
        else => return null,
    };
    return .{ .left = left_number, .right = right_number };
}

fn concatenateLists(allocator: std.mem.Allocator, left: *value_mod.List, right: *value_mod.List) !Value {
    const result = try allocator.create(value_mod.List);
    result.* = value_mod.List.init(allocator);
    errdefer result.deinit(allocator);
    try result.items.ensureUnusedCapacity(allocator, left.items.items.len + right.items.items.len);
    for (left.items.items) |item| result.items.appendAssumeCapacity(try item.deepCopy(allocator));
    for (right.items.items) |item| result.items.appendAssumeCapacity(try item.deepCopy(allocator));
    return .{ .list = result };
}

fn concatenateValues(allocator: std.mem.Allocator, left: Value, right: Value) !Value {
    const left_string = try left.toString(allocator);
    defer allocator.free(left_string);
    const right_string = try right.toString(allocator);
    defer allocator.free(right_string);
    return .{ .string = try std.mem.concat(allocator, u8, &.{ left_string, right_string }) };
}

fn compare(allocator: std.mem.Allocator, left: Value, right: Value) !std.math.Order {
    if (numericPair(left, right)) |numbers| return std.math.order(numbers.left, numbers.right);
    const left_string = try left.toString(allocator);
    defer allocator.free(left_string);
    const right_string = try right.toString(allocator);
    defer allocator.free(right_string);
    return std.mem.order(u8, left_string, right_string);
}

fn contains(allocator: std.mem.Allocator, needle: Value, haystack: Value) !bool {
    return switch (haystack) {
        .list => |list| blk: {
            for (list.items.items) |item| {
                if (try needle.isEqual(item)) break :blk true;
            }
            break :blk false;
        },
        .dict => |dict| blk: {
            const key = try needle.toString(allocator);
            defer allocator.free(key);
            break :blk dict.map.contains(key);
        },
        .string => |string| blk: {
            const substring = try needle.toString(allocator);
            defer allocator.free(substring);
            break :blk std.mem.find(u8, string, substring) != null;
        },
        else => exceptions.TemplateError.TypeError,
    };
}

// Numeric addition, list concatenation, and string concatenation of anything else.
fn evalAdd(allocator: std.mem.Allocator, left: Value, right: Value) !Value {
    return switch (left) {
        .integer => |number| switch (right) {
            .integer => |other| .{ .integer = number + other },
            .float => |other| .{ .float = @as(f64, @floatFromInt(number)) + other },
            else => concatenateValues(allocator, left, right),
        },
        .float => |number| switch (right) {
            .integer => |other| .{ .float = number + @as(f64, @floatFromInt(other)) },
            .float => |other| .{ .float = number + other },
            else => concatenateValues(allocator, left, right),
        },
        .list => |list| switch (right) {
            .list => |other| concatenateLists(allocator, list, other),
            else => concatenateValues(allocator, left, right),
        },
        else => concatenateValues(allocator, left, right),
    };
}

fn evalSub(left: Value, right: Value) !Value {
    return switch (left) {
        .integer => |number| switch (right) {
            .integer => |other| .{ .integer = number - other },
            .float => |other| .{ .float = @as(f64, @floatFromInt(number)) - other },
            else => exceptions.TemplateError.TypeError,
        },
        .float => |number| switch (right) {
            .integer => |other| .{ .float = number - @as(f64, @floatFromInt(other)) },
            .float => |other| .{ .float = number - other },
            else => exceptions.TemplateError.TypeError,
        },
        else => exceptions.TemplateError.TypeError,
    };
}

fn evalMul(left: Value, right: Value) !Value {
    return switch (left) {
        .integer => |number| switch (right) {
            .integer => |other| .{ .integer = number * other },
            .float => |other| .{ .float = @as(f64, @floatFromInt(number)) * other },
            else => exceptions.TemplateError.TypeError,
        },
        .float => |number| switch (right) {
            .integer => |other| .{ .float = number * @as(f64, @floatFromInt(other)) },
            .float => |other| .{ .float = number * other },
            else => exceptions.TemplateError.TypeError,
        },
        else => exceptions.TemplateError.TypeError,
    };
}

fn evalDiv(left: Value, right: Value) !Value {
    const numbers = numericPair(left, right) orelse return exceptions.TemplateError.TypeError;
    if (numbers.right == 0.0) return exceptions.TemplateError.DivisionByZero;
    return .{ .float = numbers.left / numbers.right };
}

fn evalFloorDiv(left: Value, right: Value) !Value {
    if (left == .integer and right == .integer) {
        if (right.integer == 0) return exceptions.TemplateError.DivisionByZero;
        return .{ .integer = @divFloor(left.integer, right.integer) };
    }
    const numbers = numericPair(left, right) orelse return exceptions.TemplateError.TypeError;
    if (numbers.right == 0.0) return exceptions.TemplateError.DivisionByZero;
    return .{ .float = @floor(numbers.left / numbers.right) };
}

fn evalMod(left: Value, right: Value) !Value {
    if (left != .integer or right != .integer) return exceptions.TemplateError.TypeError;
    if (right.integer == 0) return exceptions.TemplateError.DivisionByZero;
    return .{ .integer = @mod(left.integer, right.integer) };
}

fn evalPow(left: Value, right: Value) !Value {
    if (left == .integer and right == .integer and right.integer >= 0 and right.integer < 64) {
        if (std.math.powi(i64, left.integer, @intCast(right.integer))) |result| {
            return .{ .integer = result };
        } else |_| {}
    }
    const numbers = numericPair(left, right) orelse return exceptions.TemplateError.TypeError;
    return .{ .float = std.math.pow(f64, numbers.left, numbers.right) };
}

fn evalComparison(allocator: std.mem.Allocator, left: Value, right: Value, op: BinaryOp) !Value {
    if (op == .eq) return .{ .boolean = try left.isEqual(right) };
    if (op == .ne) return .{ .boolean = !try left.isEqual(right) };
    const order = try compare(allocator, left, right);
    return .{ .boolean = switch (op) {
        .lt => order == .lt,
        .le => order != .gt,
        .gt => order == .gt,
        .ge => order != .lt,
        else => unreachable,
    } };
}

/// Evaluates one binary expression with identical allocation, coercion, and
/// error behavior for every execution backend.
///
/// Integer pairs stay integer except under `/`, and under `**` when the exponent
/// is negative or the power overflows `i64`. `+` concatenates two lists and
/// otherwise falls back to string concatenation; `and`/`or` yield booleans, not
/// operands.
///
/// - `allocator`: Allocator a string or list result is drawn from.
/// - `left`: Left operand, borrowed.
/// - `right`: Right operand, borrowed.
/// - `op`: Operator to apply.
/// - Returns: The result, owned by the caller; fails with `error.TypeError` on
///   unsupported operand types and `error.DivisionByZero` on a zero divisor.
pub inline fn evalBinary(allocator: std.mem.Allocator, left: Value, right: Value, op: BinaryOp) !Value {
    return switch (op) {
        .add => evalAdd(allocator, left, right),
        .sub => evalSub(left, right),
        .mul => evalMul(left, right),
        .div => evalDiv(left, right),
        .floor_div => evalFloorDiv(left, right),
        .mod => evalMod(left, right),
        .pow => evalPow(left, right),
        .eq, .ne, .lt, .le, .gt, .ge => evalComparison(allocator, left, right, op),
        .and_op => .{ .boolean = (try left.isTruthy()) and (try right.isTruthy()) },
        .or_op => .{ .boolean = (try left.isTruthy()) or (try right.isTruthy()) },
        .in_op => .{ .boolean = try contains(allocator, left, right) },
    };
}

/// Negates a value as Python's unary `-` does, for every execution backend
/// and the optimizer alike: an integer (the most negative one wraps), a float
/// with its fraction kept, a boolean as the integer it is.
///
/// - `value`: The operand, borrowed.
/// - Returns: The negation; fails with `error.TypeError` for anything that is
///   not a number, a numeric string included.
pub fn negate(value: Value) exceptions.TemplateError!Value {
    return switch (value) {
        .integer => |number| .{ .integer = -%number },
        .float => |number| .{ .float = -number },
        .boolean => |flag| .{ .integer = -@as(i64, @intFromBool(flag)) },
        else => exceptions.TemplateError.TypeError,
    };
}

/// Builds an undefined value that remembers the name it stands for.
///
/// - `allocator`: Allocator the name copy is drawn from.
/// - `name`: Name the undefined reports, copied.
/// - `behavior`: How the undefined reacts to use.
/// - `logger`: Logger for accesses, borrowed; null for none.
/// - Returns: The undefined value; the caller owns the name copy.
pub fn undefinedValue(allocator: std.mem.Allocator, name: []const u8, behavior: value_mod.UndefinedBehavior, logger: ?*const value_mod.UndefinedLogger) !Value {
    return .{ .undefined = .{
        .name = try allocator.dupe(u8, name),
        .behavior = behavior,
        .logger = logger,
    } };
}

/// Shared Python-style subscript semantics for node, AST, and bytecode paths.
///
/// Lists and strings take negative indexes from the end; strings index by byte.
/// A missing key, an out-of-range index, or an unsubscriptable object yields
/// undefined rather than an error.
///
/// - `allocator`: Allocator the result is drawn from.
/// - `object`: Value being subscripted, borrowed.
/// - `index`: Subscript, borrowed; converted to an integer for lists and strings
///   and to a string for dicts.
/// - `default_behavior`: Undefined behavior for a missing item.
/// - Returns: A deep copy of the item, owned by the caller; fails with
///   `error.UndefinedError` when `object` is a strict undefined and
///   `error.TypeError` when a list or string index is not an integer.
pub fn getItem(allocator: std.mem.Allocator, object: Value, index: Value, default_behavior: value_mod.UndefinedBehavior) !Value {
    if (object == .undefined) {
        const undefined_value = object.undefined;
        undefined_value.logAccess("getItem");
        if (undefined_value.behavior == .strict) return exceptions.TemplateError.UndefinedError;
        return undefinedValue(allocator, "item", undefined_value.behavior, undefined_value.logger);
    }

    return switch (object) {
        .list => |list| blk: {
            const raw_index = index.toInteger() orelse return exceptions.TemplateError.TypeError;
            const length: i64 = @intCast(list.items.items.len);
            const normalized = if (raw_index < 0) length + raw_index else raw_index;
            if (normalized < 0 or normalized >= length) break :blk undefinedValue(allocator, "item", default_behavior, null);
            break :blk list.items.items[@intCast(normalized)].deepCopy(allocator);
        },
        .dict => |dict| blk: {
            const key = try index.toString(allocator);
            defer allocator.free(key);
            const item = dict.get(key) orelse break :blk undefinedValue(allocator, "item", default_behavior, null);
            break :blk item.deepCopy(allocator);
        },
        .string => |string| blk: {
            const raw_index = index.toInteger() orelse return exceptions.TemplateError.TypeError;
            const length: i64 = @intCast(string.len);
            const normalized = if (raw_index < 0) length + raw_index else raw_index;
            if (normalized < 0 or normalized >= length) break :blk undefinedValue(allocator, "item", default_behavior, null);
            break :blk .{ .string = try allocator.dupe(u8, string[@intCast(normalized) .. @as(usize, @intCast(normalized)) + 1]) };
        },
        .custom => |custom| (try custom.getItem(index, allocator)) orelse try undefinedValue(allocator, "item", default_behavior, null),
        else => undefinedValue(allocator, "item", default_behavior, null),
    };
}

/// Materializes Jinja iteration values with identical list, string, and mapping
/// behavior for AST and bytecode execution.
///
/// Mapping iteration yields keys; string iteration yields one-byte strings; any
/// other value yields an empty list.
///
/// - `allocator`: Allocator the list and its items are drawn from.
/// - `iterable`: Value to iterate, borrowed.
/// - Returns: A new list of deep copies, owned by the caller (release with
///   `List.deinit`, which also destroys it); fails only on allocation.
pub fn collectIterationItems(allocator: std.mem.Allocator, iterable: Value) !*value_mod.List {
    const items = try allocator.create(value_mod.List);
    items.* = value_mod.List.init(allocator);
    errdefer items.deinit(allocator);

    switch (iterable) {
        .list => |list| {
            try items.items.ensureTotalCapacity(allocator, list.items.items.len);
            for (list.items.items) |item| items.items.appendAssumeCapacity(try item.deepCopy(allocator));
        },
        .string => |string| {
            try items.items.ensureTotalCapacity(allocator, string.len);
            for (string) |character| {
                items.items.appendAssumeCapacity(.{ .string = try allocator.print("{c}", .{character}) });
            }
        },
        .dict => |dict| {
            try items.items.ensureTotalCapacity(allocator, dict.map.count());
            var iterator = dict.map.iterator();
            while (iterator.next()) |entry| {
                items.items.appendAssumeCapacity(try dict.keyValue(allocator, entry.key_ptr.*));
            }
        },
        else => {},
    }
    return items;
}

/// Builds the public dictionary representation of a template context.
///
/// Holds the context's exported variables that resolve to something defined,
/// plus an entry keyed by the context's name when it has one.
///
/// - `allocator`: Allocator the dictionary and its values are drawn from.
/// - `ctx`: Context pointer exposing `name`, `exported_vars`, and `resolve`.
/// - Returns: A dict value owned by the caller; fails only on allocation.
pub fn contextToValue(allocator: std.mem.Allocator, ctx: anytype) !Value {
    const dictionary = try allocator.create(value_mod.Dict);
    dictionary.* = value_mod.Dict.init(allocator);
    errdefer dictionary.deinit(allocator);

    if (ctx.name) |name| {
        try dictionary.set(name, .{ .string = try allocator.dupe(u8, name) });
    }
    var exported = ctx.exported_vars.iterator();
    while (exported.next()) |entry| {
        const resolved = ctx.resolve(entry.key_ptr.*);
        if (resolved != .undefined) try dictionary.set(entry.key_ptr.*, try resolved.deepCopy(allocator));
    }
    return .{ .dict = dictionary };
}

// -----------------------------------------------------------------------------
// Unit Tests

test "mixed numeric semantics preserve fractions" {
    const result = try evalBinary(std.testing.allocator, .{ .integer = 42 }, .{ .float = 0.5 }, .add);
    try std.testing.expectEqual(@as(f64, 42.5), result.float);
    try std.testing.expect(!(try evalBinary(std.testing.allocator, .{ .integer = 42 }, .{ .float = 42.5 }, .eq)).boolean);
}

test "integer floor division follows Python sign semantics" {
    const result = try evalBinary(std.testing.allocator, .{ .integer = -3 }, .{ .integer = 2 }, .floor_div);
    try std.testing.expectEqual(@as(i64, -2), result.integer);
}
