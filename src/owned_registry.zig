//! Ownership-safe insertion for name-keyed registries of heap objects (filters,
//! tests, extensions): the registry owns each key and each pointed-to object.

const std = @import("std");

/// Inserts an owned named pointer into a registry, replacing the previous
/// key/object pair atomically from the registry's ownership perspective.
///
/// Capacity is reserved before the old entry is removed, so a failed allocation
/// leaves the previous key and object in place. A replaced object is destroyed
/// without any per-object teardown; its `name` was the old key.
///
/// - `T`: Registry object type; must have a `name: []const u8` field.
/// - `allocator`: Allocator the key copy and the object are drawn from, and that
///   the replaced entry was drawn from.
/// - `map`: Registry to insert into; owns the stored key and object.
/// - `name`: Registry key; copied, so the caller keeps ownership.
/// - `value`: Object contents, copied into a fresh allocation whose `name` is set
///   to the key copy.
/// - Returns: Nothing; fails with `error.OutOfMemory` with the registry unchanged.
pub fn putNamed(comptime T: type, allocator: std.mem.Allocator, map: *std.StringHashMap(*T), name: []const u8, value: T) !void {
    const name_copy = try allocator.dupe(u8, name);
    errdefer allocator.free(name_copy);

    const object = try allocator.create(T);
    errdefer allocator.destroy(object);
    object.* = value;
    object.name = name_copy;

    // Reserve first so replacement cannot lose the old value on allocation failure.
    try map.ensureUnusedCapacity(1);
    if (map.fetchRemove(name)) |old| {
        allocator.free(old.key);
        allocator.destroy(old.value);
    }
    map.putAssumeCapacity(name_copy, object);
}
