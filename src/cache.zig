//! Template Caching System
//!
//! This module provides caching infrastructure for compiled templates and bytecode.
//! Caching significantly improves performance by avoiding re-parsing and re-compiling
//! templates that haven't changed.
//!
//! # Template Cache
//!
//! The `LRUCache` stores compiled template ASTs with automatic eviction of least-recently-used
//! entries when the cache reaches its size limit. Features include:
//!
//! - **LRU Eviction**: Automatically evicts least-recently-used templates
//! - **Size Limit**: Configurable maximum number of cached templates
//! - **Auto-Reload**: Detects template changes via checksums and timestamps
//! - **Statistics**: Hit rate, miss count, and eviction tracking
//!
//! # Bytecode Cache
//!
//! The `BytecodeCache` interface allows storing compiled bytecode to persistent storage,
//! enabling caching across process restarts. Implementations include:
//!
//! - **FileSystemBytecodeCache**: Stores bytecode in files on disk
//! - **MemcachedBytecodeCache**: Stores bytecode in a Memcached server
//!
//! # Usage
//!
//! ```zig
//! // Template caching is automatic when using Environment
//! var env = jinja.Environment.init(allocator);
//! // cache_size = 400 by default
//!
//! // Access cache statistics
//! if (env.getCacheStats()) |stats| {
//!     std.debug.print("Hit rate: {d:.1}%\n", .{stats.hitRate() * 100});
//! }
//!
//! // Clear cache when templates change
//! env.clearTemplateCache();
//! ```
//!
//! # Bytecode Cache Usage
//!
//! ```zig
//! var fs_cache = try jinja.cache.FileSystemBytecodeCache.init(allocator, "/tmp/jinja_cache", null);
//! defer fs_cache.deinit();
//!
//! // Check if bytecode exists
//! if (try fs_cache.cache.loadBytecode("template_key")) |bytecode| {
//!     // Use cached bytecode
//! }
//!
//! // Store bytecode
//! try fs_cache.cache.dumpBytecode("template_key", bytecode, checksum);
//! ```

const std = @import("std");
const bytecode_mod = @import("bytecode.zig");
const template_cache = @import("template_cache.zig");

/// Canonical template-cache types. Bytecode caches remain implemented below.
pub const TemplateCacheEntry = template_cache.TemplateCacheEntry;
/// LRU cache of parsed templates; see `template_cache.LRUCache`.
pub const LRUCache = template_cache.LRUCache;
/// Template-cache counters; see `template_cache.CacheStats`.
pub const CacheStats = template_cache.CacheStats;

// ============================================================================
// Bytecode Cache
// ============================================================================

/// Magic bytes that open every bytecode cache file.
///
/// Format: "vj2" + version (1 byte) + zig_version_major (1 byte) + zig_version_minor (1 byte)
pub const bc_magic: [6]u8 = .{ 'v', 'j', '2', bc_version, @truncate(@as(u32, @intCast(@import("builtin").zig_version.major))), @truncate(@as(u32, @intCast(@import("builtin").zig_version.minor))) };

/// Bytecode cache format version; increment when the bytecode format changes.
pub const bc_version: u8 = 1;

/// Holds the cached bytecode for one template.
///
/// Carries the source checksum so stale bytecode is rejected on load.
pub const Bucket = struct {
    /// Cache key; owned copy.
    key: []const u8,
    /// Checksum of the template source the bytecode must match.
    checksum: u64,
    /// Loaded bytecode, owned by the bucket; null when nothing valid was loaded.
    bytecode: ?bytecode_mod.Bytecode,
    /// Allocator the key, bytecode and serialized bytes are drawn from.
    allocator: std.mem.Allocator,

    const Self = @This();

    /// Creates an empty bucket.
    ///
    /// - `allocator`: Allocator the key copy and later bytecode are drawn from.
    /// - `key`: Cache key; copied.
    /// - `checksum`: Source checksum loaded bytecode must match.
    /// - Returns: The bucket, released with `deinit`; fails with `error.OutOfMemory`.
    pub fn init(allocator: std.mem.Allocator, key: []const u8, checksum: u64) !Self {
        return Self{
            .key = try allocator.dupe(u8, key),
            .checksum = checksum,
            .bytecode = null,
            .allocator = allocator,
        };
    }

    /// Frees the key and any loaded bytecode.
    pub fn deinit(self: *Self) void {
        self.allocator.free(self.key);
        if (self.bytecode) |*bc| {
            bc.deinit();
        }
    }

    /// Unloads and frees any bytecode, leaving the bucket empty.
    pub fn reset(self: *Self) void {
        if (self.bytecode) |*bc| {
            bc.deinit();
        }
        self.bytecode = null;
    }

    /// Loads serialized bytecode from `reader` into the bucket.
    ///
    /// A missing or mismatched magic header or checksum leaves the bucket empty
    /// rather than failing.
    ///
    /// - `reader`: `std.Io.Reader` pointer positioned at a serialized bucket.
    /// - Returns: Nothing; fails when the stream ends early after the header or on
    ///   allocation failure.
    pub fn loadBytecode(self: *Self, reader: anytype) !void {
        // Read and verify magic header
        var magic: [6]u8 = undefined;
        reader.readSliceAll(&magic) catch {
            self.reset();
            return;
        };
        if (!std.mem.eql(u8, &magic, &bc_magic)) {
            self.reset();
            return;
        }

        // Read checksum
        const stored_checksum = try reader.takeInt(u64, .little);
        if (stored_checksum != self.checksum) {
            self.reset();
            return;
        }

        // Deserialize bytecode
        self.bytecode = try deserializeBytecode(self.allocator, reader);
    }

    /// Serializes the bucket's bytecode, with header and checksum, to `writer`.
    ///
    /// - `writer`: `std.Io.Writer` pointer to write to.
    /// - Returns: Nothing; fails with `error.EmptyBucket` when no bytecode is loaded,
    ///   or with the writer's error.
    pub fn writeBytecode(self: *Self, writer: anytype) !void {
        if (self.bytecode == null) {
            return error.EmptyBucket;
        }

        // Write magic header
        try writer.writeAll(&bc_magic);

        // Write checksum
        try writer.writeInt(u64, self.checksum, .little);

        // Serialize bytecode
        try serializeBytecode(self.bytecode.?, writer);
    }

    /// Loads serialized bytecode from an in-memory buffer; see `loadBytecode`.
    ///
    /// - `data`: Serialized bucket bytes; borrowed.
    /// - Returns: Nothing; fails as `loadBytecode` does.
    pub fn bytecodeFromString(self: *Self, data: []const u8) !void {
        var reader = std.Io.Reader.fixed(data);
        try self.loadBytecode(&reader);
    }

    /// Serializes the bucket's bytecode to a fresh buffer; see `writeBytecode`.
    ///
    /// - Returns: The serialized bytes, owned by the caller and drawn from the
    ///   bucket's allocator; fails with `error.EmptyBucket` when nothing is loaded.
    pub fn bytecodeToString(self: *Self) ![]const u8 {
        var buf: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer buf.deinit();
        try self.writeBytecode(&buf.writer);
        return try buf.toOwnedSlice();
    }
};
/// Serialize bytecode to a writer
fn serializeBytecode(bc: bytecode_mod.Bytecode, writer: anytype) !void {
    // Write instruction count
    try writer.writeInt(u32, @intCast(bc.instructions.items.len), .little);

    // Write instructions
    for (bc.instructions.items) |instr| {
        try writer.writeInt(u8, @backingInt(instr.opcode), .little);
        try writer.writeInt(u32, instr.operand, .little);
    }

    // Write string pool
    try writer.writeInt(u32, @intCast(bc.strings.items.len), .little);
    for (bc.strings.items) |str| {
        try writer.writeInt(u32, @intCast(str.len), .little);
        try writer.writeAll(str);
    }

    // Write name pool
    try writer.writeInt(u32, @intCast(bc.names.items.len), .little);
    for (bc.names.items) |name| {
        try writer.writeInt(u32, @intCast(name.len), .little);
        try writer.writeAll(name);
    }

    // Note: constants pool contains AST node pointers which cannot be serialized
    // The bytecode must be regenerated if constants are needed
    try writer.writeInt(u32, 0, .little); // Placeholder for constants count
}

/// Deserialize bytecode from a reader
fn deserializeBytecode(allocator: std.mem.Allocator, reader: anytype) !bytecode_mod.Bytecode {
    var bc = bytecode_mod.Bytecode.init(allocator);
    errdefer bc.deinit();

    // Read instruction count
    const instr_count = try reader.takeInt(u32, .little);

    // Read instructions
    var i: u32 = 0;
    while (i < instr_count) : (i += 1) {
        const opcode_byte = try reader.takeInt(u8, .little);
        const operand = try reader.takeInt(u32, .little);
        const opcode: bytecode_mod.Opcode = @fromBackingInt(@intCast(opcode_byte));
        try bc.addInstruction(opcode, operand);
    }

    // Read string pool
    const str_count = try reader.takeInt(u32, .little);
    var s: u32 = 0;
    while (s < str_count) : (s += 1) {
        const str_len = try reader.takeInt(u32, .little);
        const str = try allocator.alloc(u8, str_len);
        errdefer allocator.free(str);
        reader.readSliceAll(str) catch {
            allocator.free(str);
            return error.UnexpectedEof;
        };
        try bc.strings.append(allocator, str);
    }

    // Read name pool
    const name_count = try reader.takeInt(u32, .little);
    var n: u32 = 0;
    while (n < name_count) : (n += 1) {
        const name_len = try reader.takeInt(u32, .little);
        const name = try allocator.alloc(u8, name_len);
        errdefer allocator.free(name);
        reader.readSliceAll(name) catch {
            allocator.free(name);
            return error.UnexpectedEof;
        };
        try bc.names.append(allocator, name);
    }

    // Read constants placeholder (always 0 for now)
    _ = try reader.takeInt(u32, .little);

    return bc;
}

/// Type-erased bytecode cache backend.
///
/// Implementations supply `loadBytecode` and `dumpBytecode` through the vtable.
pub const BytecodeCache = struct {
    /// Backend instance the vtable functions receive.
    ptr: *anyopaque,
    /// Backend operations.
    vtable: *const VTable,

    /// Operations a bytecode cache backend implements.
    pub const VTable = struct {
        /// Fills the bucket from the backend if a valid entry exists.
        loadBytecode: *const fn (ptr: *anyopaque, bucket: *Bucket) void,
        /// Stores the bucket's bytecode in the backend.
        dumpBytecode: *const fn (ptr: *anyopaque, bucket: *Bucket) anyerror!void,
        /// Removes every entry the backend holds, where supported.
        clear: *const fn (ptr: *anyopaque) void,
        /// Releases the backend's own resources.
        deinit: *const fn (ptr: *anyopaque) void,
    };

    /// Loads cached bytecode into `bucket`, if the backend has a valid entry.
    ///
    /// - `bucket`: Bucket to fill; left empty on a miss or any failure.
    pub fn loadBytecode(self: *BytecodeCache, bucket: *Bucket) void {
        self.vtable.loadBytecode(self.ptr, bucket);
    }

    /// Stores the bytecode held in `bucket`.
    ///
    /// - `bucket`: Bucket whose bytecode is written.
    /// - Returns: Nothing; fails with the backend's error.
    pub fn dumpBytecode(self: *BytecodeCache, bucket: *Bucket) !void {
        try self.vtable.dumpBytecode(self.ptr, bucket);
    }

    /// Removes every entry the backend holds, where the backend supports it.
    pub fn clear(self: *BytecodeCache) void {
        self.vtable.clear(self.ptr);
    }

    /// Releases the backend's resources.
    pub fn deinit(self: *BytecodeCache) void {
        self.vtable.deinit(self.ptr);
    }

    /// Derives the cache key for a template.
    ///
    /// - `name`: Template name.
    /// - `filename`: Source filename, mixed into the key when present.
    /// - Returns: The lowercase hex SHA-1 of `name` (and `|filename`), by value.
    pub fn getCacheKey(name: []const u8, filename: ?[]const u8) [40]u8 {
        var hasher = std.crypto.hash.Sha1.init(.{});
        hasher.update(name);
        if (filename) |f| {
            hasher.update("|");
            hasher.update(f);
        }
        const digest = hasher.finalResult();

        // Convert to hex string
        var result: [40]u8 = undefined;
        const hex_chars = "0123456789abcdef";
        for (digest, 0..) |byte, i| {
            result[i * 2] = hex_chars[byte >> 4];
            result[i * 2 + 1] = hex_chars[byte & 0x0f];
        }
        return result;
    }

    /// Computes the checksum a bucket is validated against.
    ///
    /// - `source`: Template source text.
    /// - Returns: The FNV-1a 64-bit hash of `source`.
    pub fn getSourceChecksum(source: []const u8) u64 {
        var hasher = std.hash.Fnv1a_64.init();
        hasher.update(source);
        return hasher.final();
    }

    /// Creates a bucket for a template and loads any cached bytecode into it.
    ///
    /// - `allocator`: Allocator the bucket is created from.
    /// - `name`: Template name, part of the cache key.
    /// - `filename`: Source filename, part of the cache key when present.
    /// - `source`: Template source, checksummed to validate cached bytecode.
    /// - Returns: The bucket, owned by the caller (`deinit` then `destroy`); fails
    ///   with `error.OutOfMemory`.
    pub fn getBucket(self: *BytecodeCache, allocator: std.mem.Allocator, name: []const u8, filename: ?[]const u8, source: []const u8) !*Bucket {
        const key = getCacheKey(name, filename);
        const checksum = getSourceChecksum(source);

        const bucket = try allocator.create(Bucket);
        errdefer allocator.destroy(bucket);
        bucket.* = try Bucket.init(allocator, &key, checksum);

        // Try to load existing bytecode
        self.loadBytecode(bucket);

        return bucket;
    }

    /// Stores `bucket` in the cache; same as `dumpBytecode`.
    ///
    /// - `bucket`: Bucket whose bytecode is written.
    /// - Returns: Nothing; fails with the backend's error.
    pub fn setBucket(self: *BytecodeCache, bucket: *Bucket) !void {
        try self.dumpBytecode(bucket);
    }
};

/// Bytecode cache backed by files in one directory.
///
/// Stores bytecode files on disk for persistence across application restarts.
pub const FileSystemBytecodeCache = struct {
    /// Allocator the directory, pattern and file paths are drawn from.
    allocator: std.mem.Allocator,
    /// Directory cache files live in; owned copy.
    directory: []const u8,
    /// File name pattern; `%s` is replaced by the bucket key. Owned copy.
    pattern: []const u8,
    /// Interface handle; valid only once `getCache` has pointed it at this value.
    cache: BytecodeCache,

    const Self = @This();

    /// File name pattern used when `init` is given none.
    pub const DEFAULT_PATTERN = "__jinja2_%s.cache";

    /// Creates a file-system cache, creating its directory if needed.
    ///
    /// The returned value's `cache.ptr` points at a dead stack slot; take the
    /// interface through `getCache` once the value is at its final address.
    ///
    /// - `allocator`: Allocator the directory and pattern copies are drawn from.
    /// - `directory`: Cache directory; null uses `/tmp/_jinja2-cache`, or
    ///   `.jinja2_cache` when `/tmp` is not accessible.
    /// - `pattern`: File name pattern with one `%s`; null uses `DEFAULT_PATTERN`.
    /// - Returns: The cache, released with `deinit`; fails on allocation or when the
    ///   directory cannot be created.
    pub fn init(allocator: std.mem.Allocator, directory: ?[]const u8, pattern: ?[]const u8) !Self {
        const dir = if (directory) |d|
            try allocator.dupe(u8, d)
        else
            try getDefaultCacheDir(allocator);
        errdefer allocator.free(dir);

        const pat = try allocator.dupe(u8, pattern orelse DEFAULT_PATTERN);

        // Ensure directory exists
        std.Io.Dir.cwd().createDirPath(std.Io.Threaded.global_single_threaded.io(), dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };

        var self = Self{
            .allocator = allocator,
            .directory = dir,
            .pattern = pat,
            .cache = undefined,
        };

        self.cache = BytecodeCache{
            .ptr = @ptrCast(&self),
            .vtable = &vtable,
        };

        return self;
    }

    /// Points the interface at this value and returns it.
    ///
    /// - Returns: The interface, borrowed from `self`; valid while `self` stays put.
    pub fn getCache(self: *Self) *BytecodeCache {
        self.cache.ptr = @ptrCast(self);
        return &self.cache;
    }

    /// Frees the directory and pattern copies; cache files are left on disk.
    pub fn deinit(self: *Self) void {
        self.allocator.free(self.directory);
        self.allocator.free(self.pattern);
    }

    /// Get default cache directory
    fn getDefaultCacheDir(allocator: std.mem.Allocator) ![]const u8 {
        // Use a user-specific subdirectory in /tmp
        const dirname = "_jinja2-cache";

        // Check if /tmp exists by trying to access it
        std.Io.Dir.cwd().access(std.Io.Threaded.global_single_threaded.io(), "/tmp", .{}) catch {
            // Fall back to current directory
            return try allocator.dupe(u8, ".jinja2_cache");
        };

        return try allocator.print("/tmp/{s}", .{dirname});
    }

    /// Get cache filename for a bucket
    fn getCacheFilename(self: *Self, bucket: *Bucket) ![]const u8 {
        // Replace %s in pattern with bucket key
        var result = std.ArrayList(u8).empty;
        errdefer result.deinit(self.allocator);
        // Final size is exactly pattern minus "%s" plus the key; reserve once.
        try result.ensureTotalCapacity(self.allocator, self.pattern.len + bucket.key.len);

        var i: usize = 0;
        while (i < self.pattern.len) {
            if (i + 1 < self.pattern.len and self.pattern[i] == '%' and self.pattern[i + 1] == 's') {
                try result.appendSlice(self.allocator, bucket.key);
                i += 2;
            } else {
                try result.append(self.allocator, self.pattern[i]);
                i += 1;
            }
        }

        const filename = try result.toOwnedSlice(self.allocator);
        defer self.allocator.free(filename);

        return try std.Io.Dir.path.join(self.allocator, &[_][]const u8{ self.directory, filename });
    }

    /// VTable implementation
    const vtable = BytecodeCache.VTable{
        .loadBytecode = loadBytecodeImpl,
        .dumpBytecode = dumpBytecodeImpl,
        .clear = clearImpl,
        .deinit = deinitImpl,
    };

    fn loadBytecodeImpl(ptr: *anyopaque, bucket: *Bucket) void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        const filename = self.getCacheFilename(bucket) catch return;
        defer self.allocator.free(filename);

        // Read entire file into memory
        const file_data = std.Io.Dir.cwd().readFileAlloc(std.Io.Threaded.global_single_threaded.io(), filename, self.allocator, .limited(1024 * 1024)) catch return;
        defer self.allocator.free(file_data);

        bucket.bytecodeFromString(file_data) catch {
            bucket.reset();
        };
    }

    fn dumpBytecodeImpl(ptr: *anyopaque, bucket: *Bucket) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        const filename = try self.getCacheFilename(bucket);
        defer self.allocator.free(filename);

        // Serialize to memory first
        const data = try bucket.bytecodeToString();
        defer self.allocator.free(data);

        // Write to temporary file first, then rename (atomic write)
        const tmp_filename = try self.allocator.print("{s}.tmp", .{filename});
        defer self.allocator.free(tmp_filename);

        const io = std.Io.Threaded.global_single_threaded.io();
        const cwd = std.Io.Dir.cwd();
        const file = try cwd.createFile(io, tmp_filename, .{});
        errdefer {
            file.close(io);
            cwd.deleteFile(io, tmp_filename) catch |err| {
                std.log.debug("zigjinja: tmp cache file cleanup failed: {s}", .{@errorName(err)});
            };
        }

        try file.writeStreamingAll(io, data);
        file.close(io);

        // Rename to final filename
        cwd.rename(tmp_filename, cwd, filename, io) catch |err| {
            cwd.deleteFile(io, tmp_filename) catch |del_err| {
                std.log.debug("zigjinja: tmp cache file cleanup failed: {s}", .{@errorName(del_err)});
            };
            return err;
        };
    }

    fn clearImpl(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        const io = std.Io.Threaded.global_single_threaded.io();
        var dir = std.Io.Dir.cwd().openDir(io, self.directory, .{ .iterate = true }) catch return;
        defer dir.close(io);

        // Build pattern for matching (replace %s with wildcard logic)
        const prefix_end = std.mem.find(u8, self.pattern, "%s") orelse return;
        const prefix = self.pattern[0..prefix_end];
        const suffix = if (prefix_end + 2 < self.pattern.len) self.pattern[prefix_end + 2 ..] else "";

        var iter = dir.iterate();
        while (iter.next(io) catch null) |entry| {
            if (entry.kind != .file) continue;

            // Check if filename matches pattern
            if (std.mem.startsWith(u8, entry.name, prefix) and
                std.mem.endsWith(u8, entry.name, suffix))
            {
                dir.deleteFile(io, entry.name) catch |err| {
                    std.log.debug("zigjinja: cache clear could not delete {s}: {s}", .{ entry.name, @errorName(err) });
                };
            }
        }
    }

    fn deinitImpl(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }
};

/// Type-erased memcached client.
///
/// This is the minimal interface required for memcached compatibility.
pub const MemcachedClient = struct {
    /// Client instance the vtable functions receive.
    ptr: *anyopaque,
    /// Client operations.
    vtable: *const VTable,

    /// Operations a memcached client implements.
    pub const VTable = struct {
        /// Fetches the value under a key, or null on a miss.
        get: *const fn (ptr: *anyopaque, key: []const u8) ?[]const u8,
        /// Stores a value under a key with an optional timeout in seconds.
        set: *const fn (ptr: *anyopaque, key: []const u8, value: []const u8, timeout: ?u32) anyerror!void,
    };

    /// Fetches the value stored under `key`.
    ///
    /// - `key`: Memcached key.
    /// - Returns: The value, owned by the client (never freed by this module); null
    ///   on a miss.
    pub fn get(self: *MemcachedClient, key: []const u8) ?[]const u8 {
        return self.vtable.get(self.ptr, key);
    }

    /// Stores `value` under `key`.
    ///
    /// - `key`: Memcached key.
    /// - `value`: Bytes to store; borrowed for the call.
    /// - `timeout`: Expiry passed to the client; null for the client's default.
    /// - Returns: Nothing; fails with the client's error.
    pub fn set(self: *MemcachedClient, key: []const u8, value: []const u8, timeout: ?u32) !void {
        try self.vtable.set(self.ptr, key, value, timeout);
    }
};

/// Bytecode cache backed by a memcached client.
///
/// Stores bytecode in memcached for distributed caching.
pub const MemcachedBytecodeCache = struct {
    /// Allocator the prefix, keys and serialized bytes are drawn from.
    allocator: std.mem.Allocator,
    /// Client the cache talks to; borrowed.
    client: *MemcachedClient,
    /// Key prefix prepended to every bucket key; owned copy.
    prefix: []const u8,
    /// Expiry passed on every store.
    timeout: ?u32,
    /// Whether client and serialization failures are swallowed.
    ignore_memcache_errors: bool,
    /// Interface handle; valid only once `getCache` has pointed it at this value.
    cache: BytecodeCache,

    const Self = @This();

    /// Key prefix used when `init` is given none.
    pub const DEFAULT_PREFIX = "jinja2/bytecode/";

    /// Creates a memcached-backed cache.
    ///
    /// The returned value's `cache.ptr` points at a dead stack slot; take the
    /// interface through `getCache` once the value is at its final address.
    ///
    /// - `allocator`: Allocator the prefix copy is drawn from.
    /// - `client`: Memcached client; borrowed, must outlive the cache.
    /// - `prefix`: Key prefix; null uses `DEFAULT_PREFIX`.
    /// - `timeout`: Expiry passed on every store.
    /// - `ignore_memcache_errors`: Whether store failures are swallowed.
    /// - Returns: The cache, released with `deinit`; fails with `error.OutOfMemory`.
    pub fn init(allocator: std.mem.Allocator, client: *MemcachedClient, prefix: ?[]const u8, timeout: ?u32, ignore_memcache_errors: bool) !Self {
        const pref = try allocator.dupe(u8, prefix orelse DEFAULT_PREFIX);

        var self = Self{
            .allocator = allocator,
            .client = client,
            .prefix = pref,
            .timeout = timeout,
            .ignore_memcache_errors = ignore_memcache_errors,
            .cache = undefined,
        };

        self.cache = BytecodeCache{
            .ptr = @ptrCast(&self),
            .vtable = &vtable,
        };

        return self;
    }

    /// Points the interface at this value and returns it.
    ///
    /// - Returns: The interface, borrowed from `self`; valid while `self` stays put.
    pub fn getCache(self: *Self) *BytecodeCache {
        self.cache.ptr = @ptrCast(self);
        return &self.cache;
    }

    /// Frees the prefix copy; the client is left alone.
    pub fn deinit(self: *Self) void {
        self.allocator.free(self.prefix);
    }

    /// VTable implementation
    const vtable = BytecodeCache.VTable{
        .loadBytecode = loadBytecodeImpl,
        .dumpBytecode = dumpBytecodeImpl,
        .clear = clearImpl,
        .deinit = deinitImpl,
    };

    fn loadBytecodeImpl(ptr: *anyopaque, bucket: *Bucket) void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        const key = self.allocator.print("{s}{s}", .{ self.prefix, bucket.key }) catch return;
        defer self.allocator.free(key);

        const data = self.client.get(key) orelse return;

        bucket.bytecodeFromString(data) catch {
            if (!self.ignore_memcache_errors) {
                bucket.reset();
            }
        };
    }

    fn dumpBytecodeImpl(ptr: *anyopaque, bucket: *Bucket) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        const key = try self.allocator.print("{s}{s}", .{ self.prefix, bucket.key });
        defer self.allocator.free(key);

        const data = bucket.bytecodeToString() catch |err| {
            if (!self.ignore_memcache_errors) return err;
            return;
        };
        defer self.allocator.free(data);

        self.client.set(key, data, self.timeout) catch |err| {
            if (!self.ignore_memcache_errors) return err;
        };
    }

    fn clearImpl(_: *anyopaque) void {
        // Memcached cache does not support clearing
        // This is intentional per Jinja2 spec
    }

    fn deinitImpl(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }
};
