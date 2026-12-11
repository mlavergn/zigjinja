const std = @import("std");
const jinja = @import("zigjinja");
const Environment = jinja.Environment;
const getSpontaneousEnvironment = jinja.getSpontaneousEnvironment;
const clearSpontaneousCache = jinja.clearSpontaneousCache;

fn destroyOverlay(allocator: std.mem.Allocator, overlay: *Environment) void {
    overlay.deinit();
    allocator.destroy(overlay);
}

// ============================================================================
// 5.1 Overlay Environments Tests
// ============================================================================

test "environment overlay clones registries and uses ordinary cleanup" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    // Add a custom filter to parent
    try env.addFilter("custom_filter", customTestFilter);

    // Create overlay
    const overlay_env = try env.overlay(.{});

    // Overlay should be marked as overlayed and linked to parent
    try std.testing.expect(overlay_env.overlayed);
    try std.testing.expectEqual(&env, overlay_env.linked_to.?);

    // Overlay should have access to the parent's filter through its owned clone.
    try std.testing.expect(overlay_env.getFilter("custom_filter") != null);

    destroyOverlay(allocator, overlay_env);
    // Parent resources remain valid after overlay cleanup.
    try std.testing.expect(env.getFilter("custom_filter") != null);
}

test "environment overlay remains valid when parent is destroyed first" {
    const allocator = std.testing.allocator;
    var env = Environment.init(allocator);
    try env.addFilter("custom_filter", customTestFilter);
    const overlay_env = try env.overlay(.{});

    env.deinit();
    defer destroyOverlay(allocator, overlay_env);

    try std.testing.expect(overlay_env.getFilter("custom_filter") != null);
    try overlay_env.addFilter("overlay_only", customTestFilter);
    try std.testing.expect(overlay_env.getFilter("overlay_only") != null);
}

test "environment overlay can override settings" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    // Parent has trim_blocks = false (default)
    try std.testing.expect(!env.trim_blocks);

    // Create overlay with different settings
    const overlay_env = try env.overlay(.{
        .trim_blocks = true,
        .lstrip_blocks = true,
        .autoescape = .{ .bool = true },
    });
    defer destroyOverlay(allocator, overlay_env);

    // Overlay should have overridden settings
    try std.testing.expect(overlay_env.trim_blocks);
    try std.testing.expect(overlay_env.lstrip_blocks);
    try std.testing.expectEqual(true, overlay_env.autoescape.bool);

    // Parent should be unchanged
    try std.testing.expect(!env.trim_blocks);
    try std.testing.expect(!env.lstrip_blocks);
}

test "environment overlay has its own cache" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    // Create overlay
    const overlay_env = try env.overlay(.{});
    defer destroyOverlay(allocator, overlay_env);

    // Both should have caches
    try std.testing.expect(env.template_cache != null);
    try std.testing.expect(overlay_env.template_cache != null);

    // Caches should be different instances
    try std.testing.expect(env.template_cache != overlay_env.template_cache);
}

test "environment overlay can override cache size" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    // Create overlay with no cache
    const overlay_env = try env.overlay(.{
        .cache_size = 0,
    });
    defer destroyOverlay(allocator, overlay_env);

    // Overlay should have no cache
    try std.testing.expect(overlay_env.template_cache == null);
    try std.testing.expectEqual(@as(usize, 0), overlay_env.cache_size);
}

test "environment overlay can override delimiters" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    // Create overlay with custom delimiters
    const overlay_env = try env.overlay(.{
        .block_start_string = "<%",
        .block_end_string = "%>",
        .variable_start_string = "<<",
        .variable_end_string = ">>",
    });
    defer destroyOverlay(allocator, overlay_env);

    try std.testing.expectEqualStrings("<%", overlay_env.block_start_string);
    try std.testing.expectEqualStrings("%>", overlay_env.block_end_string);
    try std.testing.expectEqualStrings("<<", overlay_env.variable_start_string);
    try std.testing.expectEqualStrings(">>", overlay_env.variable_end_string);

    // Parent should be unchanged
    try std.testing.expectEqualStrings("{%", env.block_start_string);
    try std.testing.expectEqualStrings("%}", env.block_end_string);
}

// ============================================================================
// 5.2 Finalize Callback Tests
// ============================================================================

fn nullToEmptyFinalize(_: std.mem.Allocator, val: jinja.Value) jinja.Value {
    // Convert null to empty string
    return switch (val) {
        .null => jinja.Value{ .string = "" },
        else => val,
    };
}

fn uppercaseFinalize(allocator: std.mem.Allocator, val: jinja.Value) jinja.Value {
    // Convert strings to uppercase
    return switch (val) {
        .string => |s| blk: {
            const upper = allocator.alloc(u8, s.len) catch return val;
            for (s, 0..) |c, i| {
                upper[i] = std.ascii.toUpper(c);
            }
            break :blk jinja.Value{ .string = upper };
        },
        else => val,
    };
}

test "environment finalize callback is initially null" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    try std.testing.expect(env.finalize == null);
}

test "environment finalize callback can be set" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    env.finalize = nullToEmptyFinalize;
    try std.testing.expect(env.finalize != null);
}

test "environment applyFinalize returns value unchanged when no callback" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    const val = jinja.Value{ .string = "test" };
    const result = env.applyFinalize(val);

    try std.testing.expectEqualStrings("test", result.string);
}

test "environment applyFinalize applies callback when set" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    env.finalize = nullToEmptyFinalize;

    // Test with null value - should become empty string
    const null_val = jinja.Value{ .null = {} };
    const result = env.applyFinalize(null_val);

    try std.testing.expectEqualStrings("", result.string);
}

test "environment overlay inherits finalize from parent" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    env.finalize = nullToEmptyFinalize;

    // Create overlay without overriding finalize
    const overlay_env = try env.overlay(.{});
    defer destroyOverlay(allocator, overlay_env);

    // Overlay should have same finalize callback
    try std.testing.expectEqual(env.finalize, overlay_env.finalize);
}

test "environment overlay can override finalize" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    env.finalize = nullToEmptyFinalize;

    // Create overlay with different finalize
    const overlay_env = try env.overlay(.{
        .finalize = uppercaseFinalize,
    });
    defer destroyOverlay(allocator, overlay_env);

    // Overlay should have different finalize
    try std.testing.expectEqual(uppercaseFinalize, overlay_env.finalize.?);
    try std.testing.expectEqual(nullToEmptyFinalize, env.finalize.?);
}

// ============================================================================
// 5.3 Spontaneous Environments Tests
// ============================================================================

test "spontaneous environment is created with default settings" {
    const allocator = std.testing.allocator;
    defer clearSpontaneousCache(allocator);

    const env = try getSpontaneousEnvironment(allocator, .{});

    // Should be marked as shared
    try std.testing.expect(env.shared);

    // Should have default settings
    try std.testing.expectEqualStrings("{%", env.block_start_string);
    try std.testing.expectEqualStrings("%}", env.block_end_string);
}

test "spontaneous environment is cached and reused" {
    const allocator = std.testing.allocator;
    defer clearSpontaneousCache(allocator);

    const env1 = try getSpontaneousEnvironment(allocator, .{});
    const env2 = try getSpontaneousEnvironment(allocator, .{});

    // Should return the same instance
    try std.testing.expectEqual(env1, env2);
}

test "spontaneous environment with different options creates different instances" {
    const allocator = std.testing.allocator;
    defer clearSpontaneousCache(allocator);

    const env1 = try getSpontaneousEnvironment(allocator, .{});
    const env2 = try getSpontaneousEnvironment(allocator, .{
        .trim_blocks = true,
    });

    // Should be different instances
    try std.testing.expect(env1 != env2);
}

test "spontaneous environment can have custom delimiters" {
    const allocator = std.testing.allocator;
    defer clearSpontaneousCache(allocator);

    const env = try getSpontaneousEnvironment(allocator, .{
        .block_start_string = "<%",
        .block_end_string = "%>",
    });

    try std.testing.expectEqualStrings("<%", env.block_start_string);
    try std.testing.expectEqualStrings("%>", env.block_end_string);
}

test "clear spontaneous cache removes all cached environments" {
    const allocator = std.testing.allocator;

    // Create some spontaneous environments
    _ = try getSpontaneousEnvironment(allocator, .{});
    _ = try getSpontaneousEnvironment(allocator, .{ .trim_blocks = true });

    // Clear cache
    clearSpontaneousCache(allocator);

    // Creating a new one should succeed (cache is cleared)
    const env = try getSpontaneousEnvironment(allocator, .{});
    try std.testing.expect(env.shared);

    // Clean up
    clearSpontaneousCache(allocator);
}

test "spontaneous cache destroys entries with their creating allocators" {
    clearSpontaneousCache(std.testing.allocator);
    var first_gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    var second_gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});

    _ = try getSpontaneousEnvironment(first_gpa.allocator(), .{ .trim_blocks = true });
    _ = try getSpontaneousEnvironment(second_gpa.allocator(), .{ .enable_async = true });
    clearSpontaneousCache(std.testing.allocator);

    try std.testing.expectEqual(0, first_gpa.deinit());
    try std.testing.expectEqual(0, second_gpa.deinit());
}

test "spontaneous cache key includes behavior-bearing options" {
    const allocator = std.testing.allocator;
    defer clearSpontaneousCache(allocator);

    const base = try getSpontaneousEnvironment(allocator, .{});
    const newline = try getSpontaneousEnvironment(allocator, .{ .newline_sequence = "\r\n" });
    const async_env = try getSpontaneousEnvironment(allocator, .{ .enable_async = true });
    const no_cache = try getSpontaneousEnvironment(allocator, .{ .cache_size = 0 });
    const no_reload = try getSpontaneousEnvironment(allocator, .{ .auto_reload = false });

    try std.testing.expect(base != newline);
    try std.testing.expect(base != async_env);
    try std.testing.expect(base != no_cache);
    try std.testing.expect(base != no_reload);
    try std.testing.expectEqualStrings("\r\n", newline.newline_sequence);
    try std.testing.expect(no_cache.template_cache == null);
}

test "dynamic spontaneous options bypass the shared cache" {
    const allocator = std.testing.allocator;
    const first = try getSpontaneousEnvironment(allocator, .{ .finalize = uppercaseFinalize });
    const second = try getSpontaneousEnvironment(allocator, .{ .finalize = uppercaseFinalize });
    defer destroyOverlay(allocator, first);
    defer destroyOverlay(allocator, second);

    try std.testing.expect(first != second);
    try std.testing.expect(!first.shared);
    try std.testing.expect(!second.shared);
}

test "spontaneous environments own custom configuration strings" {
    const allocator = std.testing.allocator;
    defer clearSpontaneousCache(allocator);
    const delimiter = try allocator.dupe(u8, "<%");
    const env = try getSpontaneousEnvironment(allocator, .{ .block_start_string = delimiter });
    allocator.free(delimiter);

    try std.testing.expectEqualStrings("<%", env.block_start_string);
}

test "spontaneous cache eviction cleans all recorded entries" {
    const allocator = std.testing.allocator;
    defer clearSpontaneousCache(allocator);
    const delimiters = [_][]const u8{ "<%0", "<%1", "<%2", "<%3", "<%4", "<%5", "<%6", "<%7", "<%8", "<%9", "<%10" };
    for (delimiters) |delimiter| {
        _ = try getSpontaneousEnvironment(allocator, .{ .block_start_string = delimiter });
    }
}

// ============================================================================
// 5.4 Global Functions Tests (Jinja2 parity: range, dict, lipsum)
// ============================================================================

test "environment has builtin global functions" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    // Check that builtin globals are registered
    try std.testing.expect(env.getGlobal("range") != null);
    try std.testing.expect(env.getGlobal("dict") != null);
    try std.testing.expect(env.getGlobal("lipsum") != null);
}

test "range global function with single argument" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    // Get range global
    const range_val = env.getGlobal("range") orelse return error.TestUnexpectedResult;
    try std.testing.expect(range_val == .callable);

    // Call range(5)
    var args = [_]jinja.Value{jinja.Value{ .integer = 5 }};
    const result = try range_val.callable.func.?(allocator, &args, null, null);
    defer result.deinit(allocator);

    // Check result is a list [0, 1, 2, 3, 4]
    try std.testing.expect(result == .list);
    try std.testing.expectEqual(@as(usize, 5), result.list.items.items.len);
    try std.testing.expectEqual(@as(i64, 0), result.list.items.items[0].integer);
    try std.testing.expectEqual(@as(i64, 1), result.list.items.items[1].integer);
    try std.testing.expectEqual(@as(i64, 4), result.list.items.items[4].integer);
}

test "range global function with two arguments" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    // Get range global
    const range_val = env.getGlobal("range") orelse return error.TestUnexpectedResult;

    // Call range(2, 7)
    var args = [_]jinja.Value{
        jinja.Value{ .integer = 2 },
        jinja.Value{ .integer = 7 },
    };
    const result = try range_val.callable.func.?(allocator, &args, null, null);
    defer result.deinit(allocator);

    // Check result is a list [2, 3, 4, 5, 6]
    try std.testing.expect(result == .list);
    try std.testing.expectEqual(@as(usize, 5), result.list.items.items.len);
    try std.testing.expectEqual(@as(i64, 2), result.list.items.items[0].integer);
    try std.testing.expectEqual(@as(i64, 6), result.list.items.items[4].integer);
}

test "range global function with three arguments (step)" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    // Get range global
    const range_val = env.getGlobal("range") orelse return error.TestUnexpectedResult;

    // Call range(0, 10, 2)
    var args = [_]jinja.Value{
        jinja.Value{ .integer = 0 },
        jinja.Value{ .integer = 10 },
        jinja.Value{ .integer = 2 },
    };
    const result = try range_val.callable.func.?(allocator, &args, null, null);
    defer result.deinit(allocator);

    // Check result is a list [0, 2, 4, 6, 8]
    try std.testing.expect(result == .list);
    try std.testing.expectEqual(@as(usize, 5), result.list.items.items.len);
    try std.testing.expectEqual(@as(i64, 0), result.list.items.items[0].integer);
    try std.testing.expectEqual(@as(i64, 2), result.list.items.items[1].integer);
    try std.testing.expectEqual(@as(i64, 8), result.list.items.items[4].integer);
}

test "range global function with negative step" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    // Get range global
    const range_val = env.getGlobal("range") orelse return error.TestUnexpectedResult;

    // Call range(10, 0, -2)
    var args = [_]jinja.Value{
        jinja.Value{ .integer = 10 },
        jinja.Value{ .integer = 0 },
        jinja.Value{ .integer = -2 },
    };
    const result = try range_val.callable.func.?(allocator, &args, null, null);
    defer result.deinit(allocator);

    // Check result is a list [10, 8, 6, 4, 2]
    try std.testing.expect(result == .list);
    try std.testing.expectEqual(@as(usize, 5), result.list.items.items.len);
    try std.testing.expectEqual(@as(i64, 10), result.list.items.items[0].integer);
    try std.testing.expectEqual(@as(i64, 2), result.list.items.items[4].integer);
}

test "dict global function returns empty dict" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    // Get dict global
    const dict_val = env.getGlobal("dict") orelse return error.TestUnexpectedResult;
    try std.testing.expect(dict_val == .callable);

    // Call dict() with no arguments
    var args = [_]jinja.Value{};
    const result = try dict_val.callable.func.?(allocator, &args, null, null);
    defer result.deinit(allocator);

    // Check result is an empty dict
    try std.testing.expect(result == .dict);
    try std.testing.expectEqual(@as(usize, 0), result.dict.map.count());
}

/// One `dict(first)` through the global, its result freed.
///
/// - `allocator`: The allocator under test; owns the result until it is freed.
/// - `first`: The positional argument; borrowed.
fn dictGlobalOnce(allocator: std.mem.Allocator, first: jinja.Value) !void {
    var args = [_]jinja.Value{first};
    const result = try jinja.utils.dictGlobal(allocator, &args, null, null);
    result.deinit(allocator);
}

/// One `namespace(first)` through the global, its result freed.
///
/// - `allocator`: The allocator under test; owns the result until it is freed.
/// - `first`: The positional argument; borrowed.
fn namespaceGlobalOnce(allocator: std.mem.Allocator, first: jinja.Value) !void {
    var args = [_]jinja.Value{first};
    const result = try jinja.utils.namespaceGlobal(allocator, &args, null, null);
    result.deinit(allocator);
}

test "dict and namespace globals keep integer keys and free cleanly when an allocation fails" {
    const allocator = std.testing.allocator;

    // a mapping whose key was written as an integer
    const mapping = try allocator.create(jinja.value.Dict);
    mapping.* = jinja.value.Dict.init(allocator);
    const mapping_val: jinja.Value = .{ .dict = mapping };
    defer mapping_val.deinit(allocator);
    try mapping.set("1", .{ .string = try allocator.dupe(u8, "one") });
    try mapping.setIntKey("1", 1);

    // a list of one pair whose key is an integer
    const pairs = try allocator.create(jinja.value.List);
    pairs.* = jinja.value.List.init(allocator);
    const pairs_val: jinja.Value = .{ .list = pairs };
    defer pairs_val.deinit(allocator);
    const pair = try allocator.create(jinja.value.List);
    pair.* = jinja.value.List.init(allocator);
    try pairs.items.append(allocator, .{ .list = pair });
    try pair.items.append(allocator, .{ .integer = 2 });
    try pair.items.append(allocator, .{ .string = try allocator.dupe(u8, "two") });

    for ([_]jinja.Value{ mapping_val, pairs_val }, [_]i64{ 1, 2 }) |first, key| {
        var args = [_]jinja.Value{first};
        const result = try jinja.utils.dictGlobal(allocator, &args, null, null);
        defer result.deinit(allocator);
        var text: [20]u8 = undefined;
        try std.testing.expectEqual(key, result.dict.intKey(try std.fmt.bufPrint(&text, "{d}", .{key})).?);

        // the copy is owned by the result once bound, so a failure binding
        // its integer key must not free it a second time
        try std.testing.checkAllAllocationFailures(allocator, dictGlobalOnce, .{first});
        try std.testing.checkAllAllocationFailures(allocator, namespaceGlobalOnce, .{first});
    }
}

/// One `cycler(item, item)` and one `joiner('; ')`, their results checked and freed.
///
/// - `allocator`: The allocator under test; owns the results until they are freed.
/// - `item`: The value cycled; borrowed.
fn cyclerJoinerOnce(allocator: std.mem.Allocator, item: jinja.Value) !void {
    var args = [_]jinja.Value{ item, item };
    const cycler = try jinja.utils.cyclerGlobal(allocator, &args, null, null);
    defer cycler.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), cycler.dict.get("_items").?.list.items.items.len);
    var sep = [_]jinja.Value{.{ .string = "; " }};
    const joiner = try jinja.utils.joinerGlobal(allocator, &sep, null, null);
    defer joiner.deinit(allocator);
    try std.testing.expectEqualStrings("; ", joiner.dict.get("_sep").?.string);
}

/// One `Namespace` filled and copied with `toDict`, everything freed.
///
/// - `allocator`: The allocator under test; owns the namespace and the copy.
fn namespaceToDictOnce(allocator: std.mem.Allocator) !void {
    var ns = jinja.utils.Namespace.init(allocator);
    defer ns.deinit();
    // a failed `set` leaves the value with the caller
    const one: jinja.Value = .{ .string = try allocator.dupe(u8, "one") };
    ns.set("a", one) catch |err| {
        one.deinit(allocator);
        return err;
    };
    try ns.set("b", .{ .integer = 2 });
    const dict = try ns.toDict();
    defer dict.deinit(allocator);
    try std.testing.expectEqualStrings("one", dict.dict.get("a").?.string);
}

test "cycler, joiner and Namespace.toDict free cleanly when an allocation fails" {
    const allocator = std.testing.allocator;
    const item: jinja.Value = .{ .string = "x" };
    try cyclerJoinerOnce(allocator, item);
    try std.testing.checkAllAllocationFailures(allocator, cyclerJoinerOnce, .{item});
    try namespaceToDictOnce(allocator);
    try std.testing.checkAllAllocationFailures(allocator, namespaceToDictOnce, .{});
}

test "lipsum global function returns lorem ipsum text" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    // Get lipsum global
    const lipsum_val = env.getGlobal("lipsum") orelse return error.TestUnexpectedResult;
    try std.testing.expect(lipsum_val == .callable);

    // Call lipsum(1, false) - 1 paragraph, no HTML
    var args = [_]jinja.Value{
        jinja.Value{ .integer = 1 },
        jinja.Value{ .boolean = false },
    };
    const result = try lipsum_val.callable.func.?(allocator, &args, null, null);
    defer result.deinit(allocator);

    // Check result is a string containing lorem ipsum
    try std.testing.expect(result == .string);
    try std.testing.expect(result.string.len > 0);
    try std.testing.expect(std.mem.find(u8, result.string, "lorem") != null);
}

test "lipsum global function with HTML wrapping" {
    const allocator = std.testing.allocator;

    var env = Environment.init(allocator);
    defer env.deinit();

    // Get lipsum global
    const lipsum_val = env.getGlobal("lipsum") orelse return error.TestUnexpectedResult;

    // Call lipsum(1, true) - 1 paragraph, with HTML
    var args = [_]jinja.Value{
        jinja.Value{ .integer = 1 },
        jinja.Value{ .boolean = true },
    };
    const result = try lipsum_val.callable.func.?(allocator, &args, null, null);
    defer result.deinit(allocator);

    // Check result contains HTML paragraph tags
    try std.testing.expect(result == .string);
    try std.testing.expect(std.mem.find(u8, result.string, "<p>") != null);
    try std.testing.expect(std.mem.find(u8, result.string, "</p>") != null);
}

// ============================================================================
// Helper functions for tests
// ============================================================================

fn customTestFilter(_: std.mem.Allocator, value: jinja.Value, _: []jinja.Value, _: *const std.StringHashMap(jinja.Value), _: ?*anyopaque, _: ?*anyopaque) !jinja.Value {
    _ = value;
    return jinja.Value{ .string = "filtered" };
}
