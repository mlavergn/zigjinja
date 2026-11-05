const std = @import("std");
const zigjinja = @import("zigjinja");
const environment = zigjinja.environment;
const runtime = zigjinja.runtime;
const context = zigjinja.context;

test "filter block" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const source =
        \\{% filter upper %}
        \\hello world
        \\{% endfilter %}
    ;

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer vars.deinit();

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expect(std.mem.find(u8, result, "HELLO WORLD") != null);
}

test "filter block with trim" {
    const allocator = std.testing.allocator;

    var env = environment.Environment.init(allocator);
    defer env.deinit();

    const source =
        \\{% filter trim %}
        \\  hello world  
        \\{% endfilter %}
    ;

    var rt = runtime.Runtime.init(&env, allocator);
    defer rt.deinit();

    var vars = std.StringHashMap(context.Value).init(allocator);
    defer vars.deinit();

    const result = try rt.renderString(source, vars, "test");
    defer allocator.free(result);

    try std.testing.expect(std.mem.find(u8, result, "hello world") != null);
}
