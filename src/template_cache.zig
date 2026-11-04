//! In-memory LRU cache of parsed templates, keyed by template name, with
//! hit/miss/eviction counters. The cache owns every entry it holds.

const std = @import("std");
const nodes = @import("nodes.zig");

/// LRU Cache node for doubly-linked list
const LRUNode = struct {
    key: []const u8,
    value: *TemplateCacheEntry,
    prev: ?*LRUNode,
    next: ?*LRUNode,

    const Self = @This();

    /// Creates an unlinked node holding a copy of `key`.
    ///
    /// - `allocator`: Allocator the key copy is drawn from.
    /// - `key`: Cache key; copied, so the caller keeps ownership.
    /// - `value`: Entry the node points at; not owned by the node itself.
    /// - Returns: The node; fails with `error.OutOfMemory` when the copy fails.
    pub fn init(allocator: std.mem.Allocator, key: []const u8, value: *TemplateCacheEntry) !Self {
        return Self{
            .key = try allocator.dupe(u8, key),
            .value = value,
            .prev = null,
            .next = null,
        };
    }

    /// Frees the node's key copy; the entry it points at is left alone.
    ///
    /// - `allocator`: Allocator the key was drawn from.
    pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.key);
    }
};

/// One template held by the cache.
///
/// Stores the parsed template AST along with metadata for cache management and
/// auto-reload functionality.
pub const TemplateCacheEntry = struct {
    /// Parsed template; owned by the entry and destroyed by `deinit`.
    template: *nodes.Template,
    /// When the entry was stored, as a Unix timestamp.
    last_modified: i64, // Unix timestamp
    /// Number of cache hits served by this entry.
    access_count: usize, // Number of times accessed
    /// Checksum of the template source, compared on auto-reload.
    source_checksum: u64, // Hash/checksum of template source (for auto-reload)

    /// Tears down and destroys the owned template; the entry itself is not freed.
    ///
    /// - `allocator`: Allocator the template was drawn from.
    pub fn deinit(self: *TemplateCacheEntry, allocator: std.mem.Allocator) void {
        self.template.deinit(allocator);
        allocator.destroy(self.template);
    }

    /// Computes the checksum stored in `source_checksum`.
    ///
    /// - `source`: Template source text.
    /// - Returns: The FNV-1a 64-bit hash of `source`.
    pub fn calculateChecksum(source: []const u8) u64 {
        var hasher = std.hash.Fnv1a_64.init();
        hasher.update(source);
        return hasher.final();
    }
};

/// LRU Cache for templates
///
/// An LRU (Least Recently Used) cache implementation for storing compiled templates.
/// When the cache reaches capacity, the least recently used template is evicted.
///
/// The cache tracks statistics including hits, misses, and evictions for monitoring
/// cache performance.
///
/// # Example
///
/// ```zig
/// var cache = jinja.cache.LRUCache.init(allocator, 100);
/// defer cache.deinit();
///
/// // Add template to cache
/// const entry = try allocator.create(jinja.cache.TemplateCacheEntry);
/// entry.* = jinja.cache.TemplateCacheEntry{
///     .template = template,
///     .last_modified = std.time.timestamp(),
///     .access_count = 0,
///     .source_checksum = checksum,
/// };
/// try cache.put("template.jinja", entry);
///
/// // Get template from cache
/// if (cache.get("template.jinja")) |entry| {
///     // Use entry.template
/// }
///
/// // Get statistics
/// const stats = cache.getStats();
/// std.debug.print("Hit rate: {d:.2}%\n", .{stats.hit_rate * 100.0});
/// ```
pub const LRUCache = struct {
    /// Allocator nodes and keys are drawn from, and that entries were drawn from.
    allocator: std.mem.Allocator,
    /// Most entries held at once; zero disables caching.
    capacity: usize,
    /// Key to node index; keys are the nodes' own copies.
    map: std.StringHashMap(*LRUNode),
    /// Most recently used node.
    head: ?*LRUNode,
    /// Least recently used node, the next to be evicted.
    tail: ?*LRUNode,

    // Statistics
    /// Lookups that found an entry.
    hits: usize,
    /// Lookups that found nothing.
    misses: usize,
    /// Entries dropped to make room.
    evictions: usize,

    const Self = @This();

    /// Creates an empty cache.
    ///
    /// - `allocator`: Allocator nodes and keys are drawn from; entries handed to
    ///   `put` must come from it too.
    /// - `capacity`: Most entries held at once; zero makes `put` discard every entry.
    /// - Returns: The cache; release it with `deinit`.
    pub fn init(allocator: std.mem.Allocator, capacity: usize) Self {
        return Self{
            .allocator = allocator,
            .capacity = capacity,
            .map = std.StringHashMap(*LRUNode).init(allocator),
            .head = null,
            .tail = null,
            .hits = 0,
            .misses = 0,
            .evictions = 0,
        };
    }

    /// Destroys every entry and node and frees the index.
    pub fn deinit(self: *Self) void {
        // Free all nodes
        var current = self.head;
        while (current) |node| {
            const next = node.next;
            node.value.deinit(self.allocator);
            self.allocator.destroy(node.value);
            node.deinit(self.allocator);
            self.allocator.destroy(node);
            current = next;
        }
        self.map.deinit();
    }

    /// Looks up `key`, marking it most recently used and counting a hit or miss.
    ///
    /// - `key`: Cache key.
    /// - Returns: The entry, still owned by the cache; null on a miss.
    pub fn get(self: *Self, key: []const u8) ?*TemplateCacheEntry {
        if (self.map.get(key)) |node| {
            // Move to front (most recently used)
            self.moveToFront(node);
            self.hits += 1;
            node.value.access_count += 1;
            return node.value;
        }
        self.misses += 1;
        return null;
    }

    /// Stores `value` under `key`, taking ownership of `value`.
    ///
    /// An existing entry under `key` is destroyed and replaced; a full cache evicts
    /// its least recently used entry first. With zero capacity `value` is destroyed
    /// immediately.
    ///
    /// - `key`: Cache key; copied.
    /// - `value`: Entry to store; owned by the cache on success.
    /// - Returns: Nothing; fails with `error.OutOfMemory`, in which case `value`
    ///   stays the caller's (an eviction already made is not undone).
    pub fn put(self: *Self, key: []const u8, value: *TemplateCacheEntry) !void {
        if (self.capacity == 0) {
            value.deinit(self.allocator);
            self.allocator.destroy(value);
            return;
        }

        // Check if key already exists
        if (self.map.get(key)) |existing_node| {
            // Update value and move to front
            existing_node.value.deinit(self.allocator);
            self.allocator.destroy(existing_node.value);
            existing_node.value = value;
            self.moveToFront(existing_node);
            return;
        }

        // Check if we need to evict
        if (self.map.count() >= self.capacity) {
            try self.evict();
        }

        // Create new node
        const node = try self.allocator.create(LRUNode);
        errdefer self.allocator.destroy(node);
        node.* = try LRUNode.init(self.allocator, key, value);
        errdefer node.deinit(self.allocator);

        // Publish in the map before linking the node so allocation failure
        // leaves the existing cache topology and caller-owned value untouched.
        try self.map.put(node.key, node);
        self.addToFront(node);
    }

    /// Removes and destroys the entry under `key`.
    ///
    /// - `key`: Cache key.
    /// - Returns: Whether an entry was removed.
    pub fn remove(self: *Self, key: []const u8) bool {
        if (self.map.fetchRemove(key)) |kv| {
            const node = kv.value;
            self.removeNode(node);
            node.value.deinit(self.allocator);
            self.allocator.destroy(node.value);
            node.deinit(self.allocator);
            self.allocator.destroy(node);
            return true;
        }
        return false;
    }

    /// Reports the cache's size and counters.
    ///
    /// - Returns: A snapshot of size, capacity, hits, misses, evictions and hit rate.
    pub fn getStats(self: *const Self) CacheStats {
        const total = self.hits + self.misses;
        const hit_rate = if (total > 0) @as(f64, @floatFromInt(self.hits)) / @as(f64, @floatFromInt(total)) else 0.0;

        return CacheStats{
            .size = self.map.count(),
            .capacity = self.capacity,
            .hits = self.hits,
            .misses = self.misses,
            .evictions = self.evictions,
            .hit_rate = hit_rate,
        };
    }

    /// Reports how many entries the cache holds.
    ///
    /// - Returns: The current entry count.
    pub fn count(self: *const Self) usize {
        return self.map.count();
    }

    /// Destroys every entry and empties the cache; the counters are kept.
    pub fn clear(self: *Self) void {
        var current = self.head;
        while (current) |node| {
            const next = node.next;
            node.value.deinit(self.allocator);
            self.allocator.destroy(node.value);
            node.deinit(self.allocator);
            self.allocator.destroy(node);
            current = next;
        }
        self.map.clearAndFree();
        self.head = null;
        self.tail = null;
    }

    /// Move node to front (most recently used)
    fn moveToFront(self: *Self, node: *LRUNode) void {
        if (self.head == node) {
            return; // Already at front
        }

        self.removeNode(node);
        self.addToFront(node);
    }

    /// Add node to front
    fn addToFront(self: *Self, node: *LRUNode) void {
        node.prev = null;
        node.next = self.head;

        if (self.head) |head| {
            head.prev = node;
        } else {
            self.tail = node;
        }

        self.head = node;
    }

    /// Remove node from list
    fn removeNode(self: *Self, node: *LRUNode) void {
        if (node.prev) |prev| {
            prev.next = node.next;
        } else {
            self.head = node.next;
        }

        if (node.next) |next| {
            next.prev = node.prev;
        } else {
            self.tail = node.prev;
        }
    }

    /// Evict least recently used item
    fn evict(self: *Self) !void {
        if (self.tail) |tail| {
            _ = self.map.remove(tail.key);
            self.removeNode(tail);
            tail.value.deinit(self.allocator);
            self.allocator.destroy(tail.value);
            tail.deinit(self.allocator);
            self.allocator.destroy(tail);
            self.evictions += 1;
        }
    }
};

/// Cache statistics
///
/// Provides statistics about cache performance including hit rate, misses, and evictions.
pub const CacheStats = struct {
    /// Entries currently held.
    size: usize,
    /// Most entries the cache holds at once.
    capacity: usize,
    /// Lookups that found an entry.
    hits: usize,
    /// Lookups that found nothing.
    misses: usize,
    /// Entries dropped to make room.
    evictions: usize,
    /// `hits` over all lookups, 0.0 before the first lookup.
    hit_rate: f64,
};

// ============================================================================
