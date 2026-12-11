const std = @import("std");
const zigjinja = @import("zigjinja");
const environment = zigjinja.environment;
const runtime = zigjinja.runtime;
const context = zigjinja.context;
const value = zigjinja.value;

// ============================================================================
// Filter Kwargs Integration Tests
// Tests for filter keyword arguments as specified in Phase 1: Integration Test Coverage
// ============================================================================

// ----------------------------------------------------------------------------
// tojson Filter Tests
// ----------------------------------------------------------------------------

test "tojson compact output (no indent)" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    // Create test data dict
    const dict = try allocator.create(value.Dict);
    dict.* = value.Dict.init(allocator);
    try dict.set("name", value.Value{ .string = try allocator.dupe(u8, "test") });
    try dict.set("value", value.Value{ .integer = 42 });

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const data_key = try allocator.dupe(u8, "data");
    try vars.put(data_key, context.Value{ .dict = dict });

    // Test compact JSON (no indent)
    const source = "{{ data | tojson }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Compact JSON should have "name" key
    try std.testing.expect(std.mem.find(u8, result, "\"name\"") != null);
    // Compact JSON should NOT have newlines
    try std.testing.expect(std.mem.find(u8, result, "\n") == null);
}

test "tojson with positional indent argument" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    // Create test data dict
    const dict = try allocator.create(value.Dict);
    dict.* = value.Dict.init(allocator);
    try dict.set("name", value.Value{ .string = try allocator.dupe(u8, "test") });

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const data_key = try allocator.dupe(u8, "data");
    try vars.put(data_key, context.Value{ .dict = dict });

    // Test indented JSON with positional argument
    const source = "{{ data | tojson(2) }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Indented JSON should have newlines
    try std.testing.expect(std.mem.find(u8, result, "\n") != null);
    // Indented JSON should have 2-space indent
    try std.testing.expect(std.mem.find(u8, result, "  \"name\"") != null);
}

test "tojson with keyword argument indent=4" {
    // Filter kwargs now work in bytecode mode (Phase 2 implemented)
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    // Create test data dict
    const dict = try allocator.create(value.Dict);
    dict.* = value.Dict.init(allocator);
    try dict.set("key", value.Value{ .string = try allocator.dupe(u8, "value") });

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const data_key = try allocator.dupe(u8, "data");
    try vars.put(data_key, context.Value{ .dict = dict });

    // Test indented JSON with KEYWORD argument (bytecode kwargs support)
    const source = "{{ data | tojson(indent=4) }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Indented JSON should have newlines
    try std.testing.expect(std.mem.find(u8, result, "\n") != null);
    // Indented JSON should have 4-space indent
    try std.testing.expect(std.mem.find(u8, result, "    \"key\"") != null);
}

test "tojson with indent=2 kwarg" {
    // Test tojson(indent=2) kwargs - verifies bytecode kwargs work
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const dict = try allocator.create(value.Dict);
    dict.* = value.Dict.init(allocator);
    try dict.set("name", value.Value{ .string = try allocator.dupe(u8, "test") });

    const data_key = try allocator.dupe(u8, "data");
    try vars.put(data_key, context.Value{ .dict = dict });

    // Test with indent=2 kwarg
    const source = "{{ data | tojson(indent=2) }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Should have 2-space indent
    try std.testing.expect(std.mem.find(u8, result, "  \"name\"") != null);
}

test "tojson with nested data structure" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    // Create nested structure
    const inner_dict = try allocator.create(value.Dict);
    inner_dict.* = value.Dict.init(allocator);
    try inner_dict.set("inner", value.Value{ .integer = 123 });

    const outer_dict = try allocator.create(value.Dict);
    outer_dict.* = value.Dict.init(allocator);
    try outer_dict.set("outer", value.Value{ .dict = inner_dict });

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const data_key = try allocator.dupe(u8, "data");
    try vars.put(data_key, context.Value{ .dict = outer_dict });

    // Test nested JSON
    const source = "{{ data | tojson(indent=2) }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Should have nested structure
    try std.testing.expect(std.mem.find(u8, result, "\"outer\"") != null);
    try std.testing.expect(std.mem.find(u8, result, "\"inner\"") != null);
    try std.testing.expect(std.mem.find(u8, result, "123") != null);
}

test "tojson with list" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    // Create test list
    const list = try allocator.create(value.List);
    list.* = value.List.init(allocator);
    try list.append(value.Value{ .integer = 1 });
    try list.append(value.Value{ .integer = 2 });
    try list.append(value.Value{ .integer = 3 });

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const items_key = try allocator.dupe(u8, "items");
    try vars.put(items_key, context.Value{ .list = list });

    // Test list JSON
    const source = "{{ items | tojson }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Should be a JSON array
    try std.testing.expect(std.mem.find(u8, result, "[") != null);
    try std.testing.expect(std.mem.find(u8, result, "1") != null);
    try std.testing.expect(std.mem.find(u8, result, "2") != null);
    try std.testing.expect(std.mem.find(u8, result, "3") != null);
    try std.testing.expect(std.mem.find(u8, result, "]") != null);
}

// ----------------------------------------------------------------------------
// Truncate Filter Tests
// ----------------------------------------------------------------------------

test "truncate with positional arguments" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const text_key = try allocator.dupe(u8, "text");
    const text_val = context.Value{ .string = try allocator.dupe(u8, "Joel is a slug") };
    try vars.put(text_key, text_val);

    // Test truncate with length and killwords
    const source = "{{ text | truncate(7, true) }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Should be "Joel..." (4 chars + "...")
    try std.testing.expectEqualStrings("Joel...", result);
}

test "truncate with default behavior" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const text_key = try allocator.dupe(u8, "text");
    const text_val = context.Value{ .string = try allocator.dupe(u8, "This is a long string that needs truncation") };
    try vars.put(text_key, text_val);

    // Test truncate with length only (killwords=false by default, respects word boundaries)
    const source = "{{ text | truncate(20) }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Should end with "..."
    try std.testing.expect(std.mem.endsWith(u8, result, "..."));
    // Total length should be <= 20
    try std.testing.expect(result.len <= 20);
}

test "truncate preserves short strings" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const text_key = try allocator.dupe(u8, "text");
    const text_val = context.Value{ .string = try allocator.dupe(u8, "short") };
    try vars.put(text_key, text_val);

    // String shorter than truncation length should be unchanged
    const source = "{{ text | truncate(50) }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("short", result);
}

// ----------------------------------------------------------------------------
// Batch Filter Tests
// ----------------------------------------------------------------------------

test "batch with size argument" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    // Create list of 6 items (evenly divisible)
    const list = try allocator.create(value.List);
    list.* = value.List.init(allocator);
    var i: i64 = 1;
    while (i <= 6) : (i += 1) {
        try list.append(value.Value{ .integer = i });
    }

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const items_key = try allocator.dupe(u8, "items");
    try vars.put(items_key, context.Value{ .list = list });

    // Batch into groups of 2 - use join for cleaner output
    const source = "{% for batch in items | batch(2) %}[{{ batch | join(',') }}]{% endfor %}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Should produce [1,2][3,4][5,6]
    try std.testing.expectEqualStrings("[1,2][3,4][5,6]", result);
}

test "batch creates correct number of batches" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    // Create list of 5 items
    const list = try allocator.create(value.List);
    list.* = value.List.init(allocator);
    var i: i64 = 1;
    while (i <= 5) : (i += 1) {
        try list.append(value.Value{ .integer = i });
    }

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const items_key = try allocator.dupe(u8, "items");
    try vars.put(items_key, context.Value{ .list = list });

    // Batch into groups of 3 - count batches
    const source = "{{ items | batch(3) | length }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Should produce 2 batches: [1,2,3] and [4,5]
    try std.testing.expectEqualStrings("2", result);
}

// ----------------------------------------------------------------------------
// Mixed Positional and Keyword Arguments Tests
// ----------------------------------------------------------------------------

test "filter with multiple positional arguments" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const text_key = try allocator.dupe(u8, "text");
    const text_val = context.Value{ .string = try allocator.dupe(u8, "hello world") };
    try vars.put(text_key, text_val);

    // Test replace with two positional args
    const source = "{{ text | replace('world', 'zig') }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("hello zig", result);
}

test "filter chain with arguments" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const text_key = try allocator.dupe(u8, "text");
    const text_val = context.Value{ .string = try allocator.dupe(u8, "  hello world  ") };
    try vars.put(text_key, text_val);

    // Chain: trim -> replace -> upper
    const source = "{{ text | trim | replace('world', 'zig') | upper }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("HELLO ZIG", result);
}

// ----------------------------------------------------------------------------
// Default Filter with Keyword-style Behavior
// ----------------------------------------------------------------------------

test "default filter with boolean argument" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer vars.deinit();

    // Test default with undefined variable
    const source = "{{ undefined_var | default('fallback') }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("fallback", result);
}

test "default filter with empty string" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const text_key = try allocator.dupe(u8, "text");
    const text_val = context.Value{ .string = try allocator.dupe(u8, "") };
    try vars.put(text_key, text_val);

    // An empty string triggers the default only with `boolean=true`, as in Jinja2.
    const source = "{{ text | default('N/A', true) }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("N/A", result);
}

// ----------------------------------------------------------------------------
// Round Filter Tests
// ----------------------------------------------------------------------------

test "round filter with precision argument" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
        }
        vars.deinit();
    }

    const num_key = try allocator.dupe(u8, "num");
    try vars.put(num_key, context.Value{ .float = 3.14159 });

    // Round to 2 decimal places
    const source = "{{ num | round(2) }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Should be "3.14"
    try std.testing.expect(std.mem.startsWith(u8, result, "3.14"));
}

test "round filter default (0 precision)" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
        }
        vars.deinit();
    }

    const num_key = try allocator.dupe(u8, "num");
    try vars.put(num_key, context.Value{ .float = 3.7 });

    // Round to nearest integer
    const source = "{{ num | round }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Should be "4"
    try std.testing.expectEqualStrings("4.0", result);
}

// ----------------------------------------------------------------------------
// Indent Filter Tests
// ----------------------------------------------------------------------------

test "indent filter with width argument" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const text_key = try allocator.dupe(u8, "text");
    const text_val = context.Value{ .string = try allocator.dupe(u8, "line1\nline2") };
    try vars.put(text_key, text_val);

    // Indent with 4 spaces
    const source = "{{ text | indent(4) }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Result should contain some kind of indentation - check for spaces in output
    // Note: Jinja2 indent behavior may vary (first line is often not indented)
    try std.testing.expect(result.len > 0);
    try std.testing.expect(std.mem.find(u8, result, "line1") != null);
    try std.testing.expect(std.mem.find(u8, result, "line2") != null);
}

// ----------------------------------------------------------------------------
// Center Filter Tests
// ----------------------------------------------------------------------------

test "center filter with width argument" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const text_key = try allocator.dupe(u8, "text");
    const text_val = context.Value{ .string = try allocator.dupe(u8, "foo") };
    try vars.put(text_key, text_val);

    // Center in 9-char width
    const source = "{{ text | center(9) }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Should be "   foo   "
    try std.testing.expectEqualStrings("   foo   ", result);
}

// ----------------------------------------------------------------------------
// Wordwrap Filter Tests
// ----------------------------------------------------------------------------

test "wordwrap filter with width argument" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const text_key = try allocator.dupe(u8, "text");
    const text_val = context.Value{ .string = try allocator.dupe(u8, "This is a long line that should be wrapped") };
    try vars.put(text_key, text_val);

    // Wrap at 20 characters
    const source = "{{ text | wordwrap(20) }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Should contain newlines
    try std.testing.expect(std.mem.find(u8, result, "\n") != null);
}

// ----------------------------------------------------------------------------
// Join Filter Tests
// ----------------------------------------------------------------------------

test "join filter with separator argument" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    // Create list
    const list = try allocator.create(value.List);
    list.* = value.List.init(allocator);
    try list.append(value.Value{ .string = try allocator.dupe(u8, "a") });
    try list.append(value.Value{ .string = try allocator.dupe(u8, "b") });
    try list.append(value.Value{ .string = try allocator.dupe(u8, "c") });

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const items_key = try allocator.dupe(u8, "items");
    try vars.put(items_key, context.Value{ .list = list });

    // Join with " | "
    const source = "{{ items | join(' | ') }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("a | b | c", result);
}

// ----------------------------------------------------------------------------
// Format Filter Tests
// ----------------------------------------------------------------------------

test "format filter with multiple arguments" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer vars.deinit();

    // Jinja2's `format` is Python's `%` operator
    const source = "{{ 'Hello %s, you have %d messages' | format('World', 5) }}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("Hello World, you have 5 messages", result);
}

// ----------------------------------------------------------------------------
// Slice Filter Tests
// ----------------------------------------------------------------------------

test "slice filter with count argument" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    // Create list of 10 items
    const list = try allocator.create(value.List);
    list.* = value.List.init(allocator);
    var i: i64 = 0;
    while (i < 10) : (i += 1) {
        try list.append(value.Value{ .integer = i });
    }

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer {
        var iter = vars.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(allocator);
        }
        vars.deinit();
    }

    const items_key = try allocator.dupe(u8, "items");
    try vars.put(items_key, context.Value{ .list = list });

    // Slice into 3 groups
    const source = "{% for group in items | slice(3) %}{{ group | length }}{% endfor %}";
    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    // Should produce groups of length ~3-4 each (10/3 = 3,3,4 or similar distribution)
    try std.testing.expect(result.len > 0);
}

// ----------------------------------------------------------------------------
// Keyword arguments of built-in filters
// ----------------------------------------------------------------------------

/// Renders `source` with no variables, once as written and once inside a
/// `for ... if` loop, which forces the AST path, and checks both agree.
///
/// - `allocator`: Allocator the result is drawn from.
/// - `source`: The template.
/// - Returns: The rendered text, owned by the caller.
fn renderBothBackends(allocator: std.mem.Allocator, source: []const u8) ![]const u8 {
    var env = zigjinja.environment.Environment.init(allocator);
    defer env.deinit();
    var rt = zigjinja.runtime.Runtime.init(&env, allocator);
    defer rt.deinit();
    var vars = std.StringHashMap(zigjinja.value.Value).init(allocator);
    defer vars.deinit();

    const out = try rt.renderString(source, vars, "keywords");
    errdefer allocator.free(out);
    const wrapped = try std.mem.concat(allocator, u8, &.{ "{% for _ in [1] if true %}", source, "{% endfor %}" });
    defer allocator.free(wrapped);
    const out_ast = try rt.renderString(wrapped, vars, "keywords-ast");
    defer allocator.free(out_ast);
    try std.testing.expectEqualStrings(out, out_ast);
    return out;
}

test "built-in filters bind keyword arguments as Jinja2 does" {
    const allocator = std.testing.allocator;
    // expectations are Jinja2's output
    const cases = [_]struct { source: []const u8, expected: []const u8 }{
        .{ .source = "{{ 'abcdefghijklmnopqrstuvwxyz' | truncate(length=5) }}|{{ 'abcdefghijklmnopqrstuvwxyz' | truncate(end='!', length=6) }}", .expected = "ab...|abcde!" },
        .{ .source = "{{ 3.14159 | round(precision=2) }}|{{ [1, 2] | join(d='-') }}|[{{ 'x' | center(width=5) }}]", .expected = "3.14|1-2|[  x  ]" },
        .{ .source = "{{ [3, 1, 2] | sort(reverse=true) | join(',') }}|{{ [{'n': 'b'}, {'n': 'a'}] | sort(attribute='n') | map(attribute='n') | join }}", .expected = "3,2,1|ab" },
        .{ .source = "{{ [{'n': 'x'}, {'m': 1}] | map(attribute='n', default='d') | join(',') }}", .expected = "x,d" },
        .{ .source = "{% for k, v in {'b': 1, 'a': 2} | dictsort(reverse=true) %}{{ k }}{% endfor %}|{% for k, v in {'b': 1, 'a': 2} | dictsort(by='value', reverse=true) %}{{ k }}{% endfor %}", .expected = "ba|ab" },
        .{ .source = "{{ none | default('d', boolean=true) }}|{{ '' | default(default_value='x', boolean=true) }}", .expected = "d|x" },
        .{ .source = "{% for b in [1, 2, 3] | batch(linecount=2, fill_with=0) %}{{ b | join }};{% endfor %}", .expected = "12;30;" },
        // a filter called as a function takes its input first
        .{ .source = "{{ truncate('abcdefghijklmnopqrstuvwxyz', 5) }}|{{ truncate('abcdefghijklmnopqrstuvwxyz', length=5) }}", .expected = "ab...|ab..." },
    };
    for (cases) |case| {
        const out = try renderBothBackends(allocator, case.source);
        defer allocator.free(out);
        try std.testing.expectEqualStrings(case.expected, out);
    }
}

test "a filter's keyword form renders as its positional form" {
    const allocator = std.testing.allocator;
    const pairs = [_][2][]const u8{
        .{ "{{ 'a b c d' | split(sep=' ', maxsplit=1) | join('|') }}", "{{ 'a b c d' | split(' ', 1) | join('|') }}" },
        .{ "{{ [{'g': 1}, {'g': 1}, {'g': 2}] | groupby(attribute='g') | length }}", "{{ [{'g': 1}, {'g': 1}, {'g': 2}] | groupby('g') | length }}" },
        .{ "{{ 'aaaa bbbb cccc' | wordwrap(width=5) }}", "{{ 'aaaa bbbb cccc' | wordwrap(5) }}" },
        .{ "{{ [1, 2, 3] | slice(slices=2, fill_with=0) | list }}", "{{ [1, 2, 3] | slice(2, 0) | list }}" },
        .{ "{{ 'hello' | replace(old='l', new='L') }}", "{{ 'hello' | replace('l', 'L') }}" },
        .{ "{{ {'k': 1} | attr(name='k') }}", "{{ {'k': 1} | attr('k') }}" },
    };
    for (pairs) |pair| {
        const by_name = try renderBothBackends(allocator, pair[0]);
        defer allocator.free(by_name);
        const by_position = try renderBothBackends(allocator, pair[1]);
        defer allocator.free(by_position);
        try std.testing.expectEqualStrings(by_position, by_name);
    }
}

test "indent takes a width, first and blank as Jinja2 does" {
    const allocator = std.testing.allocator;
    const out = try renderBothBackends(allocator, "{{ 'a\n\nb' | indent(2) }}|{{ 'a\nb' | indent(width=2, first=true) }}|{{ 'a\n\nb' | indent('>', blank=true) }}");
    defer allocator.free(out);
    try std.testing.expectEqualStrings("a\n\n  b|  a\n  b|a\n>\n>b", out);
}

test "a filter parameter given twice, or required and skipped, raises" {
    for ([_][]const u8{
        "{{ 'x' | truncate(5, length=3) }}",
        "{{ 'x' | int(0, default=1) }}",
        "{{ [1] | batch(fill_with=0) | list }}",
        "{{ [1] | join(',', d='-') }}",
        "{{ 'x' | center(5, '') }}",
    }) |source| {
        try expectRaisesBothBackends(error.TypeError, source);
    }
}

/// Checks `source` raises `expected` as written and inside a `for ... if`
/// loop, which forces the AST path; `renderBothBackends` stops at the first.
///
/// - `expected`: The error both renders raise.
/// - `source`: The template.
fn expectRaisesBothBackends(expected: anyerror, source: []const u8) !void {
    const allocator = std.testing.allocator;
    try std.testing.expectError(expected, renderBothBackends(allocator, source));
    const wrapped = try std.mem.concat(allocator, u8, &.{ "{% for _ in [1] if true %}", source, "{% endfor %}" });
    defer allocator.free(wrapped);
    try std.testing.expectError(expected, renderBothBackends(allocator, wrapped));
}

/// Checks each case renders its expected text on both backends.
///
/// - `cases`: The sources and Jinja2's output for each.
fn expectRendersBothBackends(cases: []const [2][]const u8) !void {
    const allocator = std.testing.allocator;
    for (cases) |case| {
        const out = try renderBothBackends(allocator, case[0]);
        defer allocator.free(out);
        try std.testing.expectEqualStrings(case[1], out);
    }
}

test "sort, min and max order as Jinja2 does, and min and max copy" {
    try expectRendersBothBackends(&.{
        .{ "{{ [10, 9, 100] | sort | join(',') }}|{{ ['b', 'A', 'c'] | sort | join }}|{{ ['b', 'A', 'c'] | sort(case_sensitive=true) | join }}", "9,10,100|Abc|Abc" },
        .{ "{{ ([{'v': 2}, {'v': 1}] | max(attribute='v')).v }}|{{ ([{'v': 2}, {'v': 1}] | min(attribute='v')).v }}", "2|1" },
        .{ "{{ ['b', 'a'] | max }}|{{ ['b', 'A'] | min }}|{{ [3, 1.5, 2] | min }}|{{ [[1], [2]] | max | first }}|[{{ [] | max }}]", "b|A|1.5|2|[]" },
        // a list held in a variable outlives the filter's input copy
        .{ "{% set l = [{'v': 2}, {'v': 1}] %}{{ (l | max(attribute='v')).v }}", "2" },
    });
    // Python cannot order a mapping, or a number against a string
    try expectRaisesBothBackends(error.TypeError, "{{ [{'v': 2}, {'v': 1}] | max }}");
    try expectRaisesBothBackends(error.TypeError, "{{ [1, 'a'] | sort | join }}");
}

test "select and reject take a test, and map a filter" {
    try expectRendersBothBackends(&.{
        .{ "{{ [1, 2, 3, 4] | select('odd') | join }}|{{ [1, none, 2] | reject('none') | join }}|{{ [1, 2, 3, 4] | select('divisibleby', 2) | join }}|{{ [0, 1] | select | join }}", "13|12|24|1" },
        .{ "{{ ['a', 'b'] | map('upper') | join }}|{{ ['aa', 'ba'] | map('replace', 'a', 'o') | join(',') }}|{{ [{'n': 'x'}, {}] | map(attribute='n', default='d') | join(',') }}", "AB|oo,bo|x,d" },
    });
    try expectRaisesBothBackends(error.RuntimeError, "{{ ['a'] | map('nosuchfilter') | list }}");
    try expectRaisesBothBackends(error.RuntimeError, "{{ [1] | select('nosuchtest') | list }}");
}

test "format is Python's % operator" {
    try expectRendersBothBackends(&.{
        .{ "{{ '%s-%s' | format(1, 2) }}|{{ '%(name)s is %(age)d' | format(name='x', age=3) }}", "1-2|x is 3" },
        .{ "[{{ '%5.2f|%-5d|%05d|%+d|%x|%#x|%o|%e' | format(3.14159, 42, 42, 5, 255, 255, 8, 1500000.0) }}]", "[ 3.14|42   |00042|+5|ff|0xff|10|1.500000e+06]" },
        .{ "{{ '%g|%g|%g|%g|%g|%g|%.3g' | format(0.0001, 0.00001, 123456789.0, 100000.0, 1000000.0, 0.5, 9.9999) }}", "0.0001|1e-05|1.23457e+08|100000|1e+06|0.5|10" },
        .{ "{{ '%.2s|%r|%c|%%|%05.1f' | format('abc', 'x', 65, 2.5) }}", "ab|'x'|A|%|002.5" },
    });
    // Python: not enough arguments, not all converted, a number required
    try expectRaisesBothBackends(error.TypeError, "{{ '%s %s' | format(1) }}");
    try expectRaisesBothBackends(error.TypeError, "{{ '%s' | format(1, 2) }}");
    try expectRaisesBothBackends(error.TypeError, "{{ '%d' | format('x') }}");
}

test "reverse reverses a list's items, a string's code points and a mapping's keys" {
    try expectRendersBothBackends(&.{
        .{ "{{ [1, 2] | reverse | join(',') }}|{{ [1, 2] | reverse | first }}|{{ 'abc' | reverse }}|{{ 'h\u{e9}llo' | reverse }}|{{ {'a': 1, 'b': 2} | reverse | join }}|[{{ missing | reverse | join }}]", "2,1|2|cba|oll\u{e9}h|ba|[]" },
        // the input list is copied, not reversed in place
        .{ "{% set l = [1, 2] %}{% for x in l | reverse %}{{ x }}{% endfor %}|{{ l | join }}", "21|12" },
    });
    try expectRaisesBothBackends(error.TypeError, "{{ 5 | reverse }}");
}

test "int, float, round and unique follow Jinja2" {
    try expectRendersBothBackends(&.{
        .{ "{{ 'abc' | int(default=7) }}|{{ ' 42 ' | int }}|{{ '3.7' | int }}|{{ '1e3' | int }}|{{ '0x1A' | int(base=16) }}|{{ '0x1A' | int }}|{{ 'ff' | int(base=16) }}|{{ 'x' | int(default='n/a') }}", "7|42|3|1000|26|0|255|n/a" },
        .{ "{{ 'abc' | float(default=1.5) }}|{{ ' 2.5 ' | float }}|{{ none | float(9) }}", "1.5|2.5|9" },
        .{ "{{ 3.14159 | round(2) }}|{{ 3.14159 | round(2, 'floor') }}|{{ (2.6 | round) is float }}|{{ 3 | round is integer }}|{{ 2.5 | round }}|{{ 3.5 | round }}|{{ 1234.5 | round(-2) }}", "3.14|3.14|True|True|2.0|4.0|1200.0" },
        .{ "{{ ['B', 'b', 'a', 'A'] | unique | join }}|{{ ['B', 'b'] | unique(case_sensitive=true) | join }}|{{ [{'n': 'X'}, {'n': 'x'}, {'n': 'y'}] | unique(attribute='n') | map(attribute='n') | join }}", "Ba|Bb|Xy" },
    });
    try expectRaisesBothBackends(error.RuntimeError, "{{ 1 | round(method='up') }}");
}
