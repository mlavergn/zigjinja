const std = @import("std");
const zigjinja = @import("zigjinja");
const extensions = zigjinja.extensions;
const filters = zigjinja.filters;
const value = zigjinja.value;
const environment = zigjinja.environment;

test "extension registry init" {
    const allocator = std.testing.allocator;

    var registry = extensions.ExtensionRegistry.init(allocator);
    defer registry.deinit();

    try std.testing.expect(registry.extensions.items.len == 0);
}

test "extension registry register extension" {
    const allocator = std.testing.allocator;

    var registry = extensions.ExtensionRegistry.init(allocator);
    defer registry.deinit();

    // Create a simple extension
    const ext = try allocator.create(extensions.Extension);
    ext.* = try extensions.Extension.init(allocator, "test_extension");

    try registry.register(ext);

    try std.testing.expect(registry.extensions.items.len == 1);
}

test "extension registry get extension by name" {
    const allocator = std.testing.allocator;

    var registry = extensions.ExtensionRegistry.init(allocator);
    defer registry.deinit();

    // Create and register an extension
    const ext = try allocator.create(extensions.Extension);
    ext.* = try extensions.Extension.init(allocator, "my_extension");

    try registry.register(ext);

    // Get by name
    const found = registry.get("my_extension");
    try std.testing.expect(found != null);
    try std.testing.expectEqualStrings("my_extension", found.?.name);

    // Not found
    const not_found = registry.get("nonexistent");
    try std.testing.expect(not_found == null);
}

test "extension registry priority sorting" {
    const allocator = std.testing.allocator;

    var registry = extensions.ExtensionRegistry.init(allocator);
    defer registry.deinit();

    // Create extensions with different priorities
    const ext1 = try allocator.create(extensions.Extension);
    ext1.* = try extensions.Extension.init(allocator, "low_priority");
    ext1.priority = 200;

    const ext2 = try allocator.create(extensions.Extension);
    ext2.* = try extensions.Extension.init(allocator, "high_priority");
    ext2.priority = 50;

    const ext3 = try allocator.create(extensions.Extension);
    ext3.* = try extensions.Extension.init(allocator, "default_priority");
    ext3.priority = 100;

    try registry.register(ext1);
    try registry.register(ext2);
    try registry.register(ext3);

    // Should be sorted by priority (lower = higher priority)
    const exts = registry.iterExtensions();
    try std.testing.expect(exts.len == 3);
    try std.testing.expectEqualStrings("high_priority", exts[0].name);
    try std.testing.expectEqualStrings("default_priority", exts[1].name);
    try std.testing.expectEqualStrings("low_priority", exts[2].name);
}

test "extension init" {
    const allocator = std.testing.allocator;

    var ext = try extensions.Extension.init(allocator, "test_extension");
    defer ext.deinit();

    try std.testing.expectEqualStrings("test_extension", ext.name);
    try std.testing.expect(ext.priority == 100);
    try std.testing.expect(ext.environment == null);
}

test "extension add tag" {
    const allocator = std.testing.allocator;

    var ext = try extensions.Extension.init(allocator, "test_extension");
    defer ext.deinit();

    try ext.addTag("mytag");
    try ext.addTag("anothertag");

    try std.testing.expect(ext.tags.items.len == 2);
    try std.testing.expectEqualStrings("mytag", ext.tags.items[0]);
    try std.testing.expectEqualStrings("anothertag", ext.tags.items[1]);
}

test "extension registry handles tag" {
    const allocator = std.testing.allocator;

    var registry = extensions.ExtensionRegistry.init(allocator);
    defer registry.deinit();

    // Create extension with tags
    const ext = try allocator.create(extensions.Extension);
    ext.* = try extensions.Extension.init(allocator, "tag_extension");
    try ext.addTag("debug");
    try ext.addTag("cache");

    try registry.register(ext);

    try std.testing.expect(registry.handlesTag("debug"));
    try std.testing.expect(registry.handlesTag("cache"));
    try std.testing.expect(!registry.handlesTag("unknown"));
}

test "extension add filter" {
    const allocator = std.testing.allocator;

    var ext = try extensions.Extension.init(allocator, "filter_extension");
    defer ext.deinit();

    const filterFn = struct {
        fn filter(alloc: std.mem.Allocator, val: value.Value, args: []value.Value, kwargs: *const std.StringHashMap(value.Value), ctx: ?*anyopaque, env: ?*anyopaque) filters.FilterError!value.Value {
            _ = val;
            _ = args;
            _ = kwargs;
            _ = ctx;
            _ = env;
            return .{ .string = try alloc.dupe(u8, "filtered") };
        }
    }.filter;

    try ext.addFilter("myfilter", filterFn);

    try std.testing.expect(ext.filters.count() == 1);
    try std.testing.expect(ext.filters.contains("myfilter"));
}

test "extension add test" {
    const allocator = std.testing.allocator;

    var ext = try extensions.Extension.init(allocator, "test_extension");
    defer ext.deinit();

    const testFn = struct {
        fn testImpl(val: value.Value, args: []const value.Value, ctx: ?*anyopaque, env: ?*anyopaque) bool {
            _ = val;
            _ = args;
            _ = ctx;
            _ = env;
            return true;
        }
    }.testImpl;

    try ext.addTest("mytest", testFn);

    try std.testing.expect(ext.tests.count() == 1);
    try std.testing.expect(ext.tests.contains("mytest"));
}

test "extension preprocess default" {
    const allocator = std.testing.allocator;

    var ext = try extensions.Extension.init(allocator, "test_extension");
    defer ext.deinit();

    const source = "Hello {{ name }}";
    const processed = try ext.preprocess(source, null, null);
    defer allocator.free(processed);

    try std.testing.expectEqualStrings(source, processed);
}

test "extension bind to environment" {
    const allocator = std.testing.allocator;

    var ext = try extensions.Extension.init(allocator, "test_extension");
    defer ext.deinit();

    try ext.addTag("mytag");

    // Create environment
    var env = environment.Environment.init(allocator);
    defer env.deinit();

    // Bind extension to environment
    var bound = try ext.bind(&env);
    defer bound.deinit();

    try std.testing.expectEqualStrings("test_extension", bound.name);
    try std.testing.expect(bound.environment == @as(*anyopaque, @ptrCast(&env)));
    try std.testing.expect(bound.tags.items.len == 1);
    try std.testing.expectEqualStrings("mytag", bound.tags.items[0]);
}

// ============================================================================
// Built-in Extension Tests
// ============================================================================

test "do extension init" {
    const allocator = std.testing.allocator;

    var do_ext = try extensions.DoExtension.init(allocator);
    defer do_ext.deinit();

    try std.testing.expectEqualStrings("jinja2.ext.do", do_ext.extension.name);
    try std.testing.expect(do_ext.extension.tags.items.len == 1);
    try std.testing.expectEqualStrings("do", do_ext.extension.tags.items[0]);
}

test "debug extension init" {
    const allocator = std.testing.allocator;

    var debug_ext = try extensions.DebugExtension.init(allocator);
    defer debug_ext.deinit();

    try std.testing.expectEqualStrings("jinja2.ext.debug", debug_ext.extension.name);
    try std.testing.expect(debug_ext.extension.tags.items.len == 1);
    try std.testing.expectEqualStrings("debug", debug_ext.extension.tags.items[0]);
}

test "loop control extension init" {
    const allocator = std.testing.allocator;

    var lc_ext = try extensions.LoopControlExtension.init(allocator);
    defer lc_ext.deinit();

    try std.testing.expectEqualStrings("jinja2.ext.loopcontrols", lc_ext.extension.name);
    try std.testing.expect(lc_ext.extension.tags.items.len == 2);
    try std.testing.expectEqualStrings("break", lc_ext.extension.tags.items[0]);
    try std.testing.expectEqualStrings("continue", lc_ext.extension.tags.items[1]);
}
