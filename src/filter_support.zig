//! Ownership and capacity helpers shared by built-in filter categories.
const std = @import("std");
const value_mod = @import("value.zig");

/// Allocates an empty list with room for `capacity` items.
///
/// - `allocator`: Allocator the list and its storage are drawn from.
/// - `capacity`: Items to reserve up front; zero reserves nothing.
/// - Returns: The list, owned by the caller and freed with `List.deinit`, which also destroys it.
pub fn createList(allocator: std.mem.Allocator, capacity: usize) !*value_mod.List {
    const list = try allocator.create(value_mod.List);
    list.* = value_mod.List.init(allocator);
    errdefer list.deinit(allocator);
    if (capacity > 0) try list.items.ensureTotalCapacity(allocator, capacity);
    return list;
}

/// Allocates an empty dict with room for `capacity` entries.
///
/// - `allocator`: Allocator the dict and its storage are drawn from.
/// - `capacity`: Entries to reserve up front, clamped to `u32`; zero reserves nothing.
/// - Returns: The dict, owned by the caller and freed with `Dict.deinit`, which also destroys it.
pub fn createDict(allocator: std.mem.Allocator, capacity: usize) !*value_mod.Dict {
    const dict = try allocator.create(value_mod.Dict);
    dict.* = value_mod.Dict.init(allocator);
    errdefer dict.deinit(allocator);
    if (capacity > 0) {
        const map_capacity = std.math.cast(u32, capacity) orelse std.math.maxInt(u32);
        try dict.map.ensureTotalCapacity(allocator, map_capacity);
    }
    return dict;
}

/// Reports whether a dict item's attribute is truthy, as `selectattr` tests it.
///
/// - `item`: Value to inspect; anything but a dict is never truthy.
/// - `attr_name`: Key to look up in `item`.
/// - Returns: Whether the key exists and its value is truthy; a truthiness error counts as false.
pub fn attributeTruthy(item: value_mod.Value, attr_name: []const u8) bool {
    return switch (item) {
        .dict => |dict| if (dict.get(attr_name)) |attr| attr.isTruthy() catch false else false,
        else => false,
    };
}

/// Appends a deep copy of `item` to `list`, so the list owns what it holds.
///
/// - `allocator`: Allocator the copy is drawn from.
/// - `list`: List to append to.
/// - `item`: Value to copy; borrowed, left untouched.
/// - Returns: Nothing; fails with `error.OutOfMemory`, freeing the copy, when either step cannot allocate.
pub fn appendOwnedCopy(allocator: std.mem.Allocator, list: *value_mod.List, item: value_mod.Value) !void {
    var item_copy = try item.deepCopy(allocator);
    errdefer item_copy.deinit(allocator);
    try list.append(item_copy);
}

/// Appends a duplicate of `text` to `list` as an owned string value.
///
/// - `allocator`: Allocator the duplicate is drawn from.
/// - `list`: List to append to.
/// - `text`: Bytes to copy; borrowed.
/// - Returns: Nothing; fails with `error.OutOfMemory`, freeing the duplicate, when either step cannot allocate.
pub fn appendOwnedString(allocator: std.mem.Allocator, list: *value_mod.List, text: []const u8) !void {
    const owned = try allocator.dupe(u8, text);
    errdefer allocator.free(owned);
    try list.append(.{ .string = owned });
}

/// Tears down a `groupby` working map: frees every key and the map itself.
///
/// - `allocator`: Allocator the keys and lists were drawn from.
/// - `groups`: Map from owned key string to group list.
/// - `own_lists`: Whether the map still owns its lists; false once they have been handed to a result.
pub fn deinitGroups(allocator: std.mem.Allocator, groups: *std.StringHashMap(*value_mod.List), own_lists: bool) void {
    var iter = groups.iterator();
    while (iter.next()) |entry| {
        allocator.free(entry.key_ptr.*);
        if (own_lists) entry.value_ptr.*.deinit(allocator);
    }
    groups.deinit();
}

/// Bounds the output length of a URL-rewriting filter at five bytes per input byte.
///
/// - `input_len`: Length of the input in bytes.
/// - Returns: The capacity to reserve; fails with `error.OutOfMemory` when it overflows `usize`.
pub fn urlOutputCapacity(input_len: usize) !usize {
    return std.math.mul(usize, input_len, 5) catch error.OutOfMemory;
}
