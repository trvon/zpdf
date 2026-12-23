//! PDF Page Tree Parser
//!
//! PDFs store pages in a tree structure for efficiency with large documents.
//! Structure: Catalog -> Pages (root) -> [Pages | Page] -> ...
//!
//! We flatten this to a simple array for O(1) page access.

const std = @import("std");
const parser = @import("parser.zig");
const xref_mod = @import("xref.zig");

const Object = parser.Object;
const ObjRef = parser.ObjRef;
const XRefTable = xref_mod.XRefTable;

pub const Page = struct {
    /// Object reference for this page
    ref: ObjRef,
    /// Page dictionary
    dict: Object.Dict,
    /// Inherited MediaBox [x0, y0, x1, y1]
    media_box: [4]f64,
    /// Inherited CropBox (defaults to MediaBox)
    crop_box: [4]f64,
    /// Rotation in degrees (0, 90, 180, 270)
    rotation: i32,
    /// Inherited Resources dictionary
    resources: ?Object.Dict,
};

pub const PageTreeError = error{
    CatalogNotFound,
    PagesNotFound,
    InvalidPageTree,
    InvalidPageObject,
    CircularReference,
    OutOfMemory,
};

/// Resolve object reference using XRef table
pub fn resolveRef(
    allocator: std.mem.Allocator,
    data: []const u8,
    xref: *const XRefTable,
    ref: ObjRef,
    resolved_cache: *std.AutoHashMap(u32, Object),
) error{OutOfMemory}!Object {
    // Check cache first
    if (resolved_cache.get(ref.num)) |cached| {
        return cached;
    }

    const entry = xref.get(ref.num) orelse return Object{ .null = {} };

    switch (entry.entry_type) {
        .free => return Object{ .null = {} },
        .in_use => {
            if (entry.offset >= data.len) return Object{ .null = {} };

            var p = parser.Parser.initAt(allocator, data, @intCast(entry.offset));
            const indirect = p.parseIndirectObject() catch return Object{ .null = {} };

            const object = if (xref.decryptor) |*decryptor|
                try decryptor.decryptObject(allocator, data, indirect.obj, indirect.num, indirect.gen)
            else
                indirect.obj;

            try resolved_cache.put(ref.num, object);
            return object;
        },
        .compressed => {
            // Object is inside an object stream
            return resolveCompressedObject(allocator, data, xref, entry, resolved_cache);
        },
    }
}

fn resolveCompressedObject(
    allocator: std.mem.Allocator,
    data: []const u8,
    xref: *const XRefTable,
    entry: xref_mod.XRefEntry,
    resolved_cache: *std.AutoHashMap(u32, Object),
) error{OutOfMemory}!Object {
    const objstm_num = std.math.cast(u32, entry.offset) orelse return Object{ .null = {} };
    const index = entry.gen_or_index;

    // Get the object stream
    const objstm_entry = xref.get(objstm_num) orelse return Object{ .null = {} };
    if (objstm_entry.entry_type != .in_use) return Object{ .null = {} };

    // Decrypts the stream if needed. The objects inside have no encryption of
    // their own.
    const container = try resolveRef(allocator, data, xref, .{ .num = objstm_num, .gen = 0 }, resolved_cache);
    const stream = switch (container) {
        .stream => |s| s,
        else => return Object{ .null = {} },
    };

    // Decompress stream (arena-allocated, no need to free)
    const decompress = @import("decompress.zig");
    const decoded = decompress.decompressStream(
        allocator,
        stream.data,
        stream.dict.get("Filter"),
        stream.dict.get("DecodeParms"),
    ) catch return Object{ .null = {} };

    // Parse object stream header
    const n = stream.dict.getInt("N") orelse return Object{ .null = {} };
    const first = stream.dict.getInt("First") orelse return Object{ .null = {} };

    if (n <= 0) return Object{ .null = {} };
    // Offsets index the decoded stream: anything beyond usize (32-bit
    // targets) makes the object stream invalid.
    const obj_offset = std.math.cast(usize, first) orelse return Object{ .null = {} };

    // Parse offset pairs from header
    var header_parser = parser.Parser.init(allocator, decoded);
    var offsets: std.ArrayList(struct { num: u32, offset: usize }) = .empty;
    defer offsets.deinit(allocator);

    var i: i64 = 0;
    while (i < n) : (i += 1) {
        const obj = header_parser.parseObject() catch break;
        const num: u32 = switch (obj) {
            .integer => |int| std.math.cast(u32, int) orelse break,
            else => break,
        };

        const offset_obj = header_parser.parseObject() catch break;
        const offset: usize = switch (offset_obj) {
            .integer => |int| std.math.cast(usize, int) orelse break,
            else => break,
        };

        try offsets.append(allocator, .{ .num = num, .offset = offset });
    }

    // Find our object
    if (index >= offsets.items.len) return Object{ .null = {} };

    const start = std.math.add(usize, obj_offset, offsets.items[index].offset) catch return Object{ .null = {} };
    if (start >= decoded.len) return Object{ .null = {} };

    var obj_parser = parser.Parser.initAt(allocator, decoded, start);
    const result = obj_parser.parseObject() catch return Object{ .null = {} };

    try resolved_cache.put(offsets.items[index].num, result);
    return result;
}

/// Build page array from PDF document
pub fn buildPageTree(
    allocator: std.mem.Allocator,
    data: []const u8,
    xref: *const XRefTable,
) PageTreeError![]Page {
    var resolved_cache = std.AutoHashMap(u32, Object).init(allocator);
    defer resolved_cache.deinit();

    // Get Root from trailer
    const root_ref = switch (xref.trailer.get("Root") orelse return PageTreeError.CatalogNotFound) {
        .reference => |r| r,
        else => return PageTreeError.CatalogNotFound,
    };

    // Resolve catalog
    const catalog = resolveRef(allocator, data, xref, root_ref, &resolved_cache) catch
        return PageTreeError.CatalogNotFound;

    const catalog_dict = switch (catalog) {
        .dict => |d| d,
        else => return PageTreeError.CatalogNotFound,
    };

    // Get Pages reference
    const pages_ref = switch (catalog_dict.get("Pages") orelse return PageTreeError.PagesNotFound) {
        .reference => |r| r,
        else => return PageTreeError.PagesNotFound,
    };

    // Build page list
    var pages: std.ArrayList(Page) = .empty;
    errdefer pages.deinit(allocator);

    // Track visited nodes to detect cycles
    var visited = std.AutoHashMap(u32, void).init(allocator);
    defer visited.deinit();

    // Inherited attributes
    const default_mediabox = [4]f64{ 0, 0, 612, 792 }; // Letter size default

    try walkPageTree(
        allocator,
        data,
        xref,
        &resolved_cache,
        &visited,
        &pages,
        pages_ref,
        default_mediabox,
        null, // crop_box
        0, // rotation
        null, // resources
    );

    return pages.toOwnedSlice(allocator);
}

fn walkPageTree(
    allocator: std.mem.Allocator,
    data: []const u8,
    xref: *const XRefTable,
    cache: *std.AutoHashMap(u32, Object),
    visited: *std.AutoHashMap(u32, void),
    pages: *std.ArrayList(Page),
    node_ref: ObjRef,
    inherited_mediabox: [4]f64,
    inherited_cropbox: ?[4]f64,
    inherited_rotation: i32,
    inherited_resources: ?Object.Dict,
) PageTreeError!void {
    // Cycle detection
    if (visited.contains(node_ref.num)) {
        return PageTreeError.CircularReference;
    }
    visited.put(node_ref.num, {}) catch return PageTreeError.OutOfMemory;
    defer _ = visited.remove(node_ref.num);

    // Resolve node
    const node = resolveRef(allocator, data, xref, node_ref, cache) catch
        return PageTreeError.InvalidPageTree;

    const dict = switch (node) {
        .dict => |d| d,
        else => return PageTreeError.InvalidPageTree,
    };

    // Check Type — some generators omit /Type; infer from structure
    const type_name = dict.getName("Type") orelse
        if (dict.get("Kids") != null) "Pages" else "Page";

    // Get inherited attributes at this level
    const mediabox = extractBox(dict, "MediaBox") orelse inherited_mediabox;
    const cropbox = extractBox(dict, "CropBox") orelse inherited_cropbox;
    // Malformed files can hold any integer here; keep it in 0..359 so the
    // cast cannot trap.
    const rotation: i32 = if (dict.getInt("Rotate")) |r| @intCast(@mod(r, 360)) else inherited_rotation;

    var resources = inherited_resources;
    if (dict.get("Resources")) |res_obj| {
        const resolved = switch (res_obj) {
            .reference => |r| resolveRef(allocator, data, xref, r, cache) catch res_obj,
            else => res_obj,
        };
        if (resolved == .dict) {
            resources = resolved.dict;
        }
    }

    if (std.mem.eql(u8, type_name, "Pages")) {
        // Intermediate node - recurse into Kids
        const kids = dict.getArray("Kids") orelse return;

        for (kids) |kid| {
            const kid_ref = switch (kid) {
                .reference => |r| r,
                else => continue,
            };

            try walkPageTree(
                allocator,
                data,
                xref,
                cache,
                visited,
                pages,
                kid_ref,
                mediabox,
                cropbox,
                rotation,
                resources,
            );
        }
    } else if (std.mem.eql(u8, type_name, "Page")) {
        // Leaf node - add to pages list
        pages.append(allocator, .{
            .ref = node_ref,
            .dict = dict,
            .media_box = mediabox,
            .crop_box = cropbox orelse mediabox,
            .rotation = rotation,
            .resources = resources,
        }) catch return PageTreeError.OutOfMemory;
    }
    // Ignore unknown types
}

fn extractBox(dict: Object.Dict, key: []const u8) ?[4]f64 {
    const array = dict.getArray(key) orelse return null;
    if (array.len != 4) return null;

    var box: [4]f64 = undefined;
    for (array, 0..) |elem, i| {
        box[i] = switch (elem) {
            .integer => |n| @floatFromInt(n),
            .real => |n| n,
            else => return null,
        };
    }
    return box;
}

/// Get page content stream(s)
pub fn getPageContents(
    parse_allocator: std.mem.Allocator,
    scratch_allocator: std.mem.Allocator,
    data: []const u8,
    xref: *const XRefTable,
    page: Page,
    cache: *std.AutoHashMap(u32, Object),
) ![]const u8 {
    return getPageContentsLimited(parse_allocator, scratch_allocator, data, xref, page, cache, std.math.maxInt(usize));
}

/// Like getPageContents, but fails with error.OutputTooLarge once the
/// decompressed content (all streams of a /Contents array together)
/// would exceed `max_out` bytes. Decompression stops at the limit.
pub fn getPageContentsLimited(
    parse_allocator: std.mem.Allocator,
    scratch_allocator: std.mem.Allocator,
    data: []const u8,
    xref: *const XRefTable,
    page: Page,
    cache: *std.AutoHashMap(u32, Object),
    max_out: usize,
) ![]const u8 {
    const contents = page.dict.get("Contents") orelse return &[_]u8{};
    var remaining = max_out;
    return getStreamData(parse_allocator, scratch_allocator, data, xref, contents, cache, &remaining);
}

fn getStreamData(
    parse_allocator: std.mem.Allocator,
    scratch_allocator: std.mem.Allocator,
    data: []const u8,
    xref: *const XRefTable,
    obj: Object,
    cache: *std.AutoHashMap(u32, Object),
    remaining: *usize,
) ![]const u8 {
    switch (obj) {
        .reference => |ref| {
            const resolved = try resolveRef(parse_allocator, data, xref, ref, cache);
            return getStreamData(parse_allocator, scratch_allocator, data, xref, resolved, cache, remaining);
        },
        .stream => |s| {
            const decompress = @import("decompress.zig");
            const decoded = decompress.decompressStreamLimited(
                scratch_allocator,
                s.data,
                s.dict.get("Filter"),
                s.dict.get("DecodeParms"),
                remaining.*,
            ) catch |err| switch (err) {
                error.OutOfMemory, error.OutputTooLarge => return err,
                // Corrupt or unsupported filter: fall back to the raw bytes, as before.
                else => if (s.data.len > remaining.*) return error.OutputTooLarge else s.data,
            };
            remaining.* -= decoded.len;
            return decoded;
        },
        .array => |arr| {
            // Concatenate multiple content streams
            var result: std.ArrayList(u8) = .empty;
            errdefer result.deinit(scratch_allocator);

            for (arr) |item| {
                const stream_data = try getStreamData(parse_allocator, scratch_allocator, data, xref, item, cache, remaining);
                // stream_data is arena-allocated, no need to free
                try result.appendSlice(scratch_allocator, stream_data);
                try result.append(scratch_allocator, '\n'); // Separate streams
            }

            return result.toOwnedSlice(scratch_allocator);
        },
        else => return &[_]u8{},
    }
}

// ============================================================================
// TESTS
// ============================================================================

test "extractBox" {
    const allocator = std.testing.allocator;

    // Create a simple dict with MediaBox
    var entries = [_]Object.Dict.Entry{
        .{
            .key = "MediaBox",
            .value = Object{
                .array = @constCast(&[_]Object{
                    .{ .integer = 0 },
                    .{ .integer = 0 },
                    .{ .integer = 612 },
                    .{ .integer = 792 },
                }),
            },
        },
    };

    const dict = Object.Dict{ .entries = &entries };

    const box = extractBox(dict, "MediaBox");
    try std.testing.expect(box != null);
    try std.testing.expectApproxEqRel(@as(f64, 0), box.?[0], 0.001);
    try std.testing.expectApproxEqRel(@as(f64, 612), box.?[2], 0.001);

    _ = allocator;
}

test "object stream offsets beyond usize resolve to null" {
    // /First and the header offsets were @intCast to usize, which panics
    // on 32-bit targets (wasm32) for values above maxInt(u32).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const Case = struct { first: []const u8, header: []const u8 };
    const cases = [_]Case{
        .{ .first = "4", .header = "7 0" }, // control: resolves to (x)
        .{ .first = "8589934592", .header = "7 0" },
        .{ .first = "0", .header = "7 8589934592" },
        .{ .first = "9223372036854775807", .header = "7 9223372036854775807" },
    };
    for (cases) |case| {
        const body = try std.fmt.allocPrint(allocator, "{s} (x)", .{case.header});
        const data = try std.fmt.allocPrint(
            allocator,
            "1 0 obj\n<< /Type /ObjStm /N 1 /First {s} /Length {d} >>\nstream\n{s}\nendstream\nendobj\n",
            .{ case.first, body.len, body },
        );
        var xref = XRefTable.init(allocator);
        defer xref.deinit();
        try xref.entries.put(1, .{ .offset = 0, .gen_or_index = 0, .entry_type = .in_use });
        try xref.entries.put(7, .{ .offset = 1, .gen_or_index = 0, .entry_type = .compressed });
        var cache = std.AutoHashMap(u32, Object).init(allocator);
        defer cache.deinit();
        const obj = try resolveRef(allocator, data, &xref, .{ .num = 7, .gen = 0 }, &cache);
        if (std.mem.eql(u8, case.first, "4")) {
            try std.testing.expectEqualStrings("x", obj.string);
        } else {
            try std.testing.expect(obj == .null);
        }
    }
}
