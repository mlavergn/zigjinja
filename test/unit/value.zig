const std = @import("std");
const zigjinja = @import("zigjinja");
const value = zigjinja.value;

test "value toString for string" {
    const allocator = std.testing.allocator;

    var val = value.Value{ .string = try allocator.dupe(u8, "hello") };
    defer val.deinit(allocator);

    const str = try val.toString(allocator);
    defer allocator.free(str);

    try std.testing.expectEqualStrings("hello", str);
}

test "value toString for integer" {
    const allocator = std.testing.allocator;

    const val = value.Value{ .integer = 42 };
    const str = try val.toString(allocator);
    defer allocator.free(str);

    try std.testing.expectEqualStrings("42", str);
}

test "value toString for float" {
    const allocator = std.testing.allocator;

    const val = value.Value{ .float = 3.14 };
    const str = try val.toString(allocator);
    defer allocator.free(str);

    try std.testing.expect(std.mem.find(u8, str, "3") != null);
}

test "value toString for boolean" {
    const allocator = std.testing.allocator;

    const val_true = value.Value{ .boolean = true };
    const str_true = try val_true.toString(allocator);
    defer allocator.free(str_true);
    try std.testing.expectEqualStrings("True", str_true);

    const val_false = value.Value{ .boolean = false };
    const str_false = try val_false.toString(allocator);
    defer allocator.free(str_false);
    try std.testing.expectEqualStrings("False", str_false);

    // llama.cpp's engine writes them lower-case, and none as nothing
    const saved = zigjinja.value.string_style;
    zigjinja.value.string_style = .llamaCpp;
    defer zigjinja.value.string_style = saved;
    const str_llama = try val_true.toString(allocator);
    defer allocator.free(str_llama);
    try std.testing.expectEqualStrings("true", str_llama);
    const str_none = try (value.Value{ .null = {} }).toString(allocator);
    defer allocator.free(str_none);
    try std.testing.expectEqualStrings("", str_none);
}

test "value toString rejects a cyclic list" {
    const allocator = std.testing.allocator;
    const list = try allocator.create(value.List);
    list.* = value.List.init(allocator);
    try list.append(.{ .list = list });

    try std.testing.expectError(error.Overflow, (value.Value{ .list = list }).toString(allocator));

    list.items.items[0] = .{ .null = {} };
    list.deinit(allocator);
}

test "value toString rejects excessive container depth" {
    const allocator = std.testing.allocator;
    const depth = 65;
    var lists: [depth]*value.List = undefined;
    for (&lists) |*slot| {
        slot.* = try allocator.create(value.List);
        slot.*.* = value.List.init(allocator);
    }
    for (lists[0 .. depth - 1], lists[1..]) |parent, child| {
        try parent.append(.{ .list = child });
    }
    try lists[depth - 1].append(.{ .integer = 1 });

    try std.testing.expectError(error.Overflow, (value.Value{ .list = lists[0] }).toString(allocator));

    // Break ownership links from the deepest container upward so every list
    // can be deinitialized exactly once.
    var index: usize = depth - 1;
    while (index > 0) : (index -= 1) {
        lists[index - 1].items.items[0] = .{ .null = {} };
        lists[index].deinit(allocator);
    }
    lists[0].deinit(allocator);
}

test "value toInteger" {
    const val_int = value.Value{ .integer = 42 };
    try std.testing.expect(val_int.toInteger() == 42);

    const val_float = value.Value{ .float = 3.14 };
    try std.testing.expect(val_float.toInteger() == 3);

    const val_string = value.Value{ .string = "123" };
    try std.testing.expect(val_string.toInteger() == 123);

    const val_bool = value.Value{ .boolean = true };
    try std.testing.expect(val_bool.toInteger() == 1);
}

test "value toFloat" {
    const val_float = value.Value{ .float = 3.14 };
    try std.testing.expect(val_float.toFloat() == 3.14);

    const val_int = value.Value{ .integer = 42 };
    try std.testing.expect(val_int.toFloat() == 42.0);

    const val_string = value.Value{ .string = "3.14" };
    try std.testing.expect(val_string.toFloat() == 3.14);
}

test "value toBoolean" {
    const val_true = value.Value{ .boolean = true };
    try std.testing.expect(try val_true.toBoolean() == true);
    const val_false = value.Value{ .boolean = false };
    try std.testing.expect(try val_false.toBoolean() == false);
    const val_int1 = value.Value{ .integer = 1 };
    try std.testing.expect(try val_int1.toBoolean() == true);
    const val_int0 = value.Value{ .integer = 0 };
    try std.testing.expect(try val_int0.toBoolean() == false);
    const val_str_hello = value.Value{ .string = "hello" };
    try std.testing.expect(try val_str_hello.toBoolean() == true);
    const val_str_empty = value.Value{ .string = "" };
    try std.testing.expect(try val_str_empty.toBoolean() == false);
}

test "value isTruthy" {
    const val_true = value.Value{ .boolean = true };
    try std.testing.expect(try val_true.isTruthy() == true);
    const val_false = value.Value{ .boolean = false };
    try std.testing.expect(try val_false.isTruthy() == false);
    const val_int1 = value.Value{ .integer = 1 };
    try std.testing.expect(try val_int1.isTruthy() == true);
    const val_int0 = value.Value{ .integer = 0 };
    try std.testing.expect(try val_int0.isTruthy() == false);
    const val_str_hello = value.Value{ .string = "hello" };
    try std.testing.expect(try val_str_hello.isTruthy() == true);
    const val_str_empty = value.Value{ .string = "" };
    try std.testing.expect(try val_str_empty.isTruthy() == false);
}

test "value length" {
    const val_str = value.Value{ .string = "hello" };
    try std.testing.expect(val_str.length() == 5);
    const val_empty = value.Value{ .string = "" };
    try std.testing.expect(val_empty.length() == 0);
    const val_int = value.Value{ .integer = 42 };
    try std.testing.expect(val_int.length() == 0);
}

// ============================================================================
// Custom Object Tests
// ============================================================================

/// Test struct to demonstrate custom object support
const TestUser = struct {
    name: []const u8,
    age: u32,
    active: bool,

    // VTable implementation functions
    fn getFieldImpl(ptr: *anyopaque, field_name: []const u8, allocator: std.mem.Allocator) value.CallError!?value.Value {
        const self: *const TestUser = @ptrCast(@alignCast(ptr));

        if (std.mem.eql(u8, field_name, "name")) {
            return value.Value{ .string = try allocator.dupe(u8, self.name) };
        } else if (std.mem.eql(u8, field_name, "age")) {
            return value.Value{ .integer = @intCast(self.age) };
        } else if (std.mem.eql(u8, field_name, "active")) {
            return value.Value{ .boolean = self.active };
        }
        return null;
    }

    fn getMethodImpl(ptr: *anyopaque, method_name: []const u8, allocator: std.mem.Allocator) value.CallError!?value.FunctionFn {
        _ = ptr;
        _ = allocator;

        if (std.mem.eql(u8, method_name, "greet")) {
            return &greetMethod;
        }
        return null;
    }

    fn greetMethod(allocator: std.mem.Allocator, args: []value.Value, ctx: ?*anyopaque, env: ?*anyopaque) value.CallError!value.Value {
        _ = ctx;
        _ = env;

        // First arg should be the greeting prefix (or default to "Hello")
        const prefix = if (args.len > 0 and args[0] == .string)
            args[0].string
        else
            "Hello";

        const result = try allocator.print("{s}!", .{prefix});
        return value.Value{ .string = result };
    }

    fn toStringImpl(ptr: *anyopaque, allocator: std.mem.Allocator) value.CallError!?[]const u8 {
        const self: *const TestUser = @ptrCast(@alignCast(ptr));
        return try allocator.print("User({s}, {d})", .{ self.name, self.age });
    }

    fn toBoolImpl(ptr: *anyopaque) ?bool {
        const self: *const TestUser = @ptrCast(@alignCast(ptr));
        return self.active;
    }

    fn getLengthImpl(ptr: *anyopaque) ?usize {
        const self: *const TestUser = @ptrCast(@alignCast(ptr));
        return self.name.len;
    }

    // VTable for TestUser
    pub const vtable = value.CustomVTable{
        .getField = &getFieldImpl,
        .getMethod = &getMethodImpl,
        .getItem = null,
        .getLength = &getLengthImpl,
        .getIterator = null,
        .toString = &toStringImpl,
        .toBool = &toBoolImpl,
        .deinit = null,
        .type_name = "TestUser",
    };
};

test "custom object - basic creation and type check" {
    const allocator = std.testing.allocator;

    var user = TestUser{ .name = "Alice", .age = 30, .active = true };
    const custom = try value.CustomObject.init(allocator, @ptrCast(&user), &TestUser.vtable, false);

    var val = value.Value{ .custom = custom };
    defer val.deinit(allocator);

    try std.testing.expect(val.isCustom());
    try std.testing.expect(val.getCustom() != null);
    try std.testing.expect(val.getCustom().? == custom);
}

test "custom object - field access" {
    const allocator = std.testing.allocator;

    var user = TestUser{ .name = "Bob", .age = 25, .active = false };
    const custom = try value.CustomObject.init(allocator, @ptrCast(&user), &TestUser.vtable, false);

    var val = value.Value{ .custom = custom };
    defer val.deinit(allocator);

    // Test field access through CustomObject
    const name_result = try custom.getField("name", allocator);
    try std.testing.expect(name_result != null);
    var name_val = name_result.?;
    defer name_val.deinit(allocator);
    try std.testing.expect(name_val == .string);
    try std.testing.expectEqualStrings("Bob", name_val.string);

    const age_result = try custom.getField("age", allocator);
    try std.testing.expect(age_result != null);
    const age_val = age_result.?;
    try std.testing.expect(age_val == .integer);
    try std.testing.expect(age_val.integer == 25);

    const active_result = try custom.getField("active", allocator);
    try std.testing.expect(active_result != null);
    const active_val = active_result.?;
    try std.testing.expect(active_val == .boolean);
    try std.testing.expect(active_val.boolean == false);

    // Test non-existent field
    const unknown_result = try custom.getField("unknown", allocator);
    try std.testing.expect(unknown_result == null);
}

test "custom object - method access" {
    const allocator = std.testing.allocator;

    var user = TestUser{ .name = "Charlie", .age = 35, .active = true };
    const custom = try value.CustomObject.init(allocator, @ptrCast(&user), &TestUser.vtable, false);

    var val = value.Value{ .custom = custom };
    defer val.deinit(allocator);

    // Test method access
    const greet_result = try custom.getMethod("greet", allocator);
    try std.testing.expect(greet_result != null);

    // Call the method
    var args = [_]value.Value{value.Value{ .string = "Hi there" }};
    const method_result = try greet_result.?(allocator, &args, null, null);
    defer {
        var result_copy = method_result;
        result_copy.deinit(allocator);
    }
    try std.testing.expect(method_result == .string);
    try std.testing.expectEqualStrings("Hi there!", method_result.string);

    // Test non-existent method
    const unknown_method = try custom.getMethod("unknown", allocator);
    try std.testing.expect(unknown_method == null);
}

test "custom object - toString" {
    const allocator = std.testing.allocator;

    var user = TestUser{ .name = "Diana", .age = 40, .active = true };
    const custom = try value.CustomObject.init(allocator, @ptrCast(&user), &TestUser.vtable, false);

    var val = value.Value{ .custom = custom };
    defer val.deinit(allocator);

    const str = try val.toString(allocator);
    defer allocator.free(str);

    try std.testing.expectEqualStrings("User(Diana, 40)", str);
}

test "custom object - toBoolean" {
    const allocator = std.testing.allocator;

    // Active user should be truthy
    var active_user = TestUser{ .name = "Active", .age = 20, .active = true };
    const active_custom = try value.CustomObject.init(allocator, @ptrCast(&active_user), &TestUser.vtable, false);
    var active_val = value.Value{ .custom = active_custom };
    defer active_val.deinit(allocator);
    try std.testing.expect(try active_val.toBoolean() == true);

    // Inactive user should be falsy
    var inactive_user = TestUser{ .name = "Inactive", .age = 20, .active = false };
    const inactive_custom = try value.CustomObject.init(allocator, @ptrCast(&inactive_user), &TestUser.vtable, false);
    var inactive_val = value.Value{ .custom = inactive_custom };
    defer inactive_val.deinit(allocator);
    try std.testing.expect(try inactive_val.toBoolean() == false);
}

test "custom object - length" {
    const allocator = std.testing.allocator;

    var user = TestUser{ .name = "Edward", .age = 45, .active = true };
    const custom = try value.CustomObject.init(allocator, @ptrCast(&user), &TestUser.vtable, false);

    const val = value.Value{ .custom = custom };
    defer {
        var v = val;
        v.deinit(allocator);
    }

    // Length should return name length based on our implementation
    try std.testing.expect(val.length() == 6); // "Edward".len
}

test "custom object - equality" {
    const allocator = std.testing.allocator;

    var user1 = TestUser{ .name = "Frank", .age = 50, .active = true };
    const custom1 = try value.CustomObject.init(allocator, @ptrCast(&user1), &TestUser.vtable, false);
    var val1 = value.Value{ .custom = custom1 };
    defer val1.deinit(allocator);

    // Same object pointer and vtable should be equal
    const custom2 = try value.CustomObject.init(allocator, @ptrCast(&user1), &TestUser.vtable, false);
    var val2 = value.Value{ .custom = custom2 };
    defer val2.deinit(allocator);

    try std.testing.expect(try val1.isEqual(val2));

    // Different object pointer should not be equal
    var user2 = TestUser{ .name = "Frank", .age = 50, .active = true };
    const custom3 = try value.CustomObject.init(allocator, @ptrCast(&user2), &TestUser.vtable, false);
    var val3 = value.Value{ .custom = custom3 };
    defer val3.deinit(allocator);

    try std.testing.expect(!(try val1.isEqual(val3)));
}

test "custom object - deepCopy" {
    const allocator = std.testing.allocator;

    var user = TestUser{ .name = "Grace", .age = 55, .active = true };
    const custom = try value.CustomObject.init(allocator, @ptrCast(&user), &TestUser.vtable, false);

    var val = value.Value{ .custom = custom };
    defer val.deinit(allocator);

    // Deep copy should create a new CustomObject that doesn't own the data
    var copy = try val.deepCopy(allocator);
    defer copy.deinit(allocator);

    try std.testing.expect(copy.isCustom());
    try std.testing.expect(copy.getCustom().?.ptr == custom.ptr);
    try std.testing.expect(copy.getCustom().?.vtable == custom.vtable);
    try std.testing.expect(copy.getCustom().?.owns_data == false);
}

test "custom object - typeName" {
    const allocator = std.testing.allocator;

    var user = TestUser{ .name = "Helen", .age = 60, .active = true };
    const custom = try value.CustomObject.init(allocator, @ptrCast(&user), &TestUser.vtable, false);

    var val = value.Value{ .custom = custom };
    defer val.deinit(allocator);

    try std.testing.expectEqualStrings("TestUser", custom.typeName());
}

/// One `deepCopy` of `source`, checked equal and freed.
///
/// - `allocator`: The allocator under test; owns the copy until it is freed.
/// - `source`: The value copied; borrowed.
fn deepCopyOnce(allocator: std.mem.Allocator, source: zigjinja.value.Value) !void {
    const copy = try source.deepCopy(allocator);
    defer copy.deinit(allocator);
    try std.testing.expect(try copy.isEqual(source));
    try std.testing.expectEqual(@as(i64, 7), copy.dict.intKey("k").?);
}

test "deepCopy of a nested list and dict frees what it copied when an allocation fails" {
    const allocator = std.testing.allocator;

    // {"k": ["a", {"n": "b"}]}, with "k" remembered as written
    const inner = try allocator.create(zigjinja.value.Dict);
    inner.* = zigjinja.value.Dict.init(allocator);
    const inner_val: zigjinja.value.Value = .{ .dict = inner };
    try inner.set("n", .{ .string = try allocator.dupe(u8, "b") });
    const list = try allocator.create(zigjinja.value.List);
    list.* = zigjinja.value.List.init(allocator);
    try list.items.append(allocator, .{ .string = try allocator.dupe(u8, "a") });
    try list.items.append(allocator, inner_val);
    const outer = try allocator.create(zigjinja.value.Dict);
    outer.* = zigjinja.value.Dict.init(allocator);
    const source: zigjinja.value.Value = .{ .dict = outer };
    defer source.deinit(allocator);
    try outer.set("k", .{ .list = list });
    try outer.setIntKey("k", 7);

    try deepCopyOnce(allocator, source);
    try std.testing.checkAllAllocationFailures(allocator, deepCopyOnce, .{source});
}
