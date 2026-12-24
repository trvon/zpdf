//! PDF Font Encoding
//!
//! Handles conversion from PDF glyph codes to Unicode.
//!
//! Encoding precedence:
//! 1. /ToUnicode CMap (best - explicit mapping)
//! 2. /Encoding (name or dict with /Differences)
//! 3. Built-in encoding from font type
//!
//! Standard encodings: WinAnsiEncoding, MacRomanEncoding, MacExpertEncoding
//! CID fonts use CIDToGIDMap instead

const std = @import("std");
const std14 = @import("std14_metrics.zig");
const compat = @import("compat.zig");
const parser = @import("parser.zig");
const decompress = @import("decompress.zig");
const cff = @import("cff.zig");
const agl = @import("agl.zig");

const Object = parser.Object;

/// Font metrics from FontDescriptor
pub const FontMetrics = struct {
    /// Ascender height (in glyph space units, typically 1000 units = 1 em)
    ascender: f64 = 800,
    /// Descender depth (negative value)
    descender: f64 = -200,
    /// Cap height
    cap_height: f64 = 700,
    /// X-height (height of lowercase 'x')
    x_height: f64 = 500,
    /// Font bounding box [llx, lly, urx, ury]
    bbox: [4]f64 = .{ 0, -200, 1000, 800 },
    /// Default glyph width
    default_width: f64 = 600,
    /// Italic angle (negative = right-leaning)
    italic_angle: f64 = 0,
    /// Missing width (for undefined glyphs)
    missing_width: f64 = 0,
};

/// CID System Info - identifies the character collection
pub const CIDSystemInfo = struct {
    registry: []const u8 = "Adobe",
    ordering: []const u8 = "Identity",
    supplement: i32 = 0,

    pub fn isAdobeJapan(self: *const CIDSystemInfo) bool {
        return std.mem.eql(u8, self.registry, "Adobe") and
            std.mem.eql(u8, self.ordering, "Japan1");
    }

    pub fn isAdobeGB(self: *const CIDSystemInfo) bool {
        return std.mem.eql(u8, self.registry, "Adobe") and
            std.mem.eql(u8, self.ordering, "GB1");
    }

    pub fn isAdobeCNS(self: *const CIDSystemInfo) bool {
        return std.mem.eql(u8, self.registry, "Adobe") and
            std.mem.eql(u8, self.ordering, "CNS1");
    }

    pub fn isAdobeKorea(self: *const CIDSystemInfo) bool {
        return std.mem.eql(u8, self.registry, "Adobe") and
            std.mem.eql(u8, self.ordering, "Korea1");
    }

    pub fn isIdentity(self: *const CIDSystemInfo) bool {
        return std.mem.eql(u8, self.ordering, "Identity");
    }
};

/// CID to GID mapping for TrueType-based CID fonts
pub const CIDToGIDMap = struct {
    /// Mapping type
    mapping: MappingType,

    pub const MappingType = union(enum) {
        /// Identity mapping: CID = GID
        identity: void,
        /// Explicit mapping from stream
        stream_map: []const u16,
    };

    pub fn init() CIDToGIDMap {
        return .{ .mapping = .identity };
    }

    pub fn getGID(self: *const CIDToGIDMap, cid: u32) u32 {
        return switch (self.mapping) {
            .identity => cid,
            .stream_map => |map| blk: {
                if (cid < map.len) {
                    break :blk map[cid];
                }
                break :blk cid;
            },
        };
    }
};

/// Glyph widths for accurate positioning
pub const GlyphWidths = struct {
    /// Simple font: widths indexed by character code (0-255)
    simple_widths: [256]f64,
    /// CID font: widths mapped from CID ranges
    cid_widths: []const CIDWidthEntry,
    /// Default width for CID fonts
    default_width: f64,
    /// First character code (for simple fonts)
    first_char: u16,
    /// Last character code (for simple fonts)
    last_char: u16,
    allocator: std.mem.Allocator,

    pub const CIDWidthEntry = struct {
        cid_start: u32,
        cid_end: u32,
        width: f64,
    };

    pub fn init(allocator: std.mem.Allocator) GlyphWidths {
        var widths = GlyphWidths{
            .simple_widths = undefined,
            .cid_widths = &.{},
            .default_width = 1000,
            .first_char = 0,
            .last_char = 255,
            .allocator = allocator,
        };
        // Default to monospace-like widths
        for (&widths.simple_widths) |*w| {
            w.* = 600;
        }
        return widths;
    }

    pub fn deinit(self: *GlyphWidths) void {
        if (self.cid_widths.len > 0) {
            self.allocator.free(self.cid_widths);
        }
    }

    /// Get width for a character code (simple font)
    pub fn getWidth(self: *const GlyphWidths, char_code: u8) f64 {
        if (char_code < self.first_char or char_code > self.last_char) {
            return self.default_width;
        }
        return self.simple_widths[char_code];
    }

    /// Get width for a CID
    pub fn getCIDWidth(self: *const GlyphWidths, cid: u32) f64 {
        for (self.cid_widths) |entry| {
            if (cid >= entry.cid_start and cid <= entry.cid_end) {
                return entry.width;
            }
        }
        return self.default_width;
    }
};

/// Font encoding for character code to Unicode mapping
pub const FontEncoding = struct {
    /// Unicode codepoints indexed by character code (0-255 for simple fonts)
    codepoint_map: [256]u21,
    /// ToUnicode CMap ranges (for CID fonts or complex mappings)
    cmap_ranges: []const CMapRange,
    /// Fast lookup hash map for individual CMap entries (bfchar)
    cmap_hash: std.AutoHashMapUnmanaged(u32, u32),
    /// Multi-character ToUnicode mappings (for ligatures like fi, fl, ffi, ffl)
    cmap_multi: std.AutoHashMapUnmanaged(u32, []const u8),
    /// Is this a simple 8-bit encoding or complex CID encoding?
    is_cid: bool,
    /// Bytes per character (1 for simple, 1-4 for CID)
    bytes_per_char: u8,
    /// Writing mode: 0 = horizontal (default), 1 = vertical (East Asian)
    wmode: u8,
    /// Font metrics from FontDescriptor
    metrics: FontMetrics,
    /// Glyph widths
    widths: GlyphWidths,
    /// True when the font dictionary supplied /Widths (simple) or /W (CID).
    has_widths: bool = false,
    /// Glyph space to text space. 1/1000 em except for Type 3 fonts.
    font_matrix: [6]f64 = .{ 0.001, 0, 0, 0.001, 0, 0 },
    /// Composite (Type0 / CIDFont) font: widths come from /W, codes are CIDs.
    /// Unlike is_cid, a ToUnicode map does not set this.
    is_composite: bool = false,
    /// Type 3 font: glyph space and metrics come from /FontMatrix and /FontBBox.
    is_type3: bool = false,
    /// Standard 14 family when the font has no /Widths of its own.
    std14_family: ?std14.Family = null,
    /// CID system info (for CID fonts)
    cid_system_info: CIDSystemInfo,
    /// CID to GID mapping (for CIDFontType2)
    cid_to_gid_map: CIDToGIDMap,
    /// CFF Parser for Type1/Type1C/CIDFontType0C
    cff_parser: ?cff.CffParser = null,
    /// Underlying CFF data (owned)
    cff_data: ?[]const u8 = null,

    allocator: std.mem.Allocator,

    pub const CMapRange = struct {
        src_start: u32,
        src_end: u32,
        dst_start: u32,
        is_range: bool, // true = range mapping (bfrange)
    };

    pub fn init(allocator: std.mem.Allocator) FontEncoding {
        var enc = FontEncoding{
            .codepoint_map = undefined,
            .cmap_ranges = &.{},
            .cmap_hash = .{},
            .cmap_multi = .{},
            .is_cid = false,
            .bytes_per_char = 1,
            .wmode = 0,
            .metrics = .{},
            .widths = GlyphWidths.init(allocator),
            .cid_system_info = .{},
            .cid_to_gid_map = CIDToGIDMap.init(),
            .allocator = allocator,
        };

        // Default to WinAnsi
        enc.codepoint_map = win_ansi_encoding;

        return enc;
    }

    pub fn deinit(self: *FontEncoding) void {
        if (self.cmap_ranges.len > 0) {
            self.allocator.free(self.cmap_ranges);
        }
        self.cmap_hash.deinit(self.allocator);
        // Free multi-character mapping strings
        var it = self.cmap_multi.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.value_ptr.*);
        }
        self.cmap_multi.deinit(self.allocator);
        self.widths.deinit();
        // Free CIDToGIDMap stream data if present
        switch (self.cid_to_gid_map.mapping) {
            .stream_map => |map| self.allocator.free(map),
            .identity => {},
        }
        if (self.cff_parser) |*parser_inst| {
            parser_inst.deinit();
        }
        if (self.cff_data) |data| {
            self.allocator.free(data);
        }
    }

    /// Decode a string to Unicode using this encoding
    /// One shown glyph: its code, text and advance.
    pub const Glyph = struct {
        /// Character code as read from the string.
        code: u32,
        /// Bytes of the string this glyph used.
        bytes: u8,
        /// UTF-8 text (empty when unmapped; several chars for ligatures).
        text_buf: [32]u8 = undefined,
        text_len: u8 = 0,
        /// Horizontal advance in glyph space (scale by font_matrix[0]).
        width: f64,
        /// Single-byte code 32: word spacing (Tw) applies to it.
        is_space_code: bool,

        pub fn text(self: *const Glyph) []const u8 {
            return self.text_buf[0..self.text_len];
        }
    };

    const GlyphTextWriter = struct {
        glyph: *Glyph,
        pub fn writeAll(self: GlyphTextWriter, bytes: []const u8) !void {
            const room = self.glyph.text_buf.len - self.glyph.text_len;
            const n = @min(room, bytes.len);
            @memcpy(self.glyph.text_buf[self.glyph.text_len..][0..n], bytes[0..n]);
            self.glyph.text_len += @intCast(n);
        }
        pub fn writeByte(self: GlyphTextWriter, byte: u8) !void {
            try self.writeAll(&[_]u8{byte});
        }
    };

    /// Reads the glyph at data[i..]. Returns null at the end of data.
    pub fn nextGlyph(self: *const FontEncoding, data: []const u8, i: usize) ?Glyph {
        if (i >= data.len) return null;
        const code = self.readCharCode(data[i..]) orelse return null;
        var g = Glyph{
            .code = code.value,
            .bytes = code.bytes_consumed,
            .width = 0,
            .is_space_code = code.bytes_consumed == 1 and code.value == 32,
        };
        const w = GlyphTextWriter{ .glyph = &g };
        const slice = data[i .. i + code.bytes_consumed];
        if (self.is_cid) {
            self.decodeCID(slice, w) catch {};
        } else {
            self.decodeSimple(slice, w) catch {};
        }
        // decodeSimple writes ' ' for unmapped codes; keep real spaces only.
        if (g.text_len == 1 and g.text_buf[0] == ' ' and !g.is_space_code and !self.is_cid) {
            const cp = self.codepoint_map[@intCast(code.value & 0xFF)];
            if (cp != ' ') g.text_len = 0;
        }
        g.width = self.glyphWidth(code.value, g.text());
        return g;
    }

    /// Height of one em in text space. Type 3 glyph space is arbitrary, so the
    /// size given with Tf says nothing there: its FontBBox does.
    pub fn emText(self: *const FontEncoding) f64 {
        if (!self.is_type3) return 1;
        const height = @abs((self.metrics.ascender - self.metrics.descender) * self.font_matrix[3]);
        return if (height > 0) height else @abs(self.font_matrix[3]) * 1000;
    }

    /// The advance of the glyph at data[i..], without its text.
    pub fn nextAdvance(self: *const FontEncoding, data: []const u8, i: usize) ?struct { bytes: u8, width: f64, is_space_code: bool } {
        if (i >= data.len) return null;
        const code = self.readCharCode(data[i..]) orelse return null;
        var text: []const u8 = "";
        var buf: [4]u8 = undefined;
        // Only the standard fonts look their widths up by character.
        if (!self.has_widths and !self.is_composite) {
            const len = std.unicode.utf8Encode(self.codepoint_map[@intCast(code.value & 0xFF)], &buf) catch 0;
            text = buf[0..len];
        }
        return .{
            .bytes = code.bytes_consumed,
            .width = self.glyphWidth(code.value, text),
            .is_space_code = code.bytes_consumed == 1 and code.value == 32,
        };
    }

    /// The font says how wide its glyphs are, or is a standard font.
    pub fn hasAdvances(self: *const FontEncoding) bool {
        return self.has_widths or self.is_composite or self.std14_family != null;
    }

    /// Advance width in glyph space for a character code.
    pub fn glyphWidth(self: *const FontEncoding, code: u32, text_utf8: []const u8) f64 {
        if (self.is_composite) {
            return self.widths.getCIDWidth(code);
        }
        const byte: u8 = @intCast(code & 0xFF);
        if (self.has_widths) {
            if (byte >= self.widths.first_char and byte <= self.widths.last_char) {
                return self.widths.simple_widths[byte];
            }
            return self.metrics.missing_width;
        }
        if (self.std14_family) |family| {
            const view = std.unicode.Utf8View.init(text_utf8) catch return 500;
            var it = view.iterator();
            if (it.nextCodepoint()) |cp| {
                if (std14.width(family, cp)) |w| return w;
            }
            return if (family == .courier) 600 else 500;
        }
        return if (self.metrics.missing_width > 0) self.metrics.missing_width else 500;
    }

    pub fn decode(self: *const FontEncoding, data: []const u8, writer: anytype) !void {
        if (self.is_cid) {
            // For CID fonts, use CID decoding even without CMap ranges
            // (Identity encoding uses UTF-16BE directly)
            try self.decodeCID(data, writer);
        } else {
            try self.decodeSimple(data, writer);
        }
    }

    fn decodeSimple(self: *const FontEncoding, data: []const u8, writer: anytype) !void {
        for (data) |byte| {
            // Check for multi-character mapping first (ligatures)
            if (self.cmap_multi.get(byte)) |utf8_str| {
                try writer.writeAll(utf8_str);
                continue;
            }

            const codepoint = self.codepoint_map[byte];
            if (codepoint == 0) {
                // No mapping - output replacement character or space
                try writer.writeByte(' ');
            } else {
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(codepoint, &buf) catch 1;
                try writer.writeAll(buf[0..len]);
            }
        }
    }

    fn decodeCID(self: *const FontEncoding, data: []const u8, writer: anytype) !void {
        var i: usize = 0;

        while (i < data.len) {
            // Try to read character code (1-4 bytes depending on font)
            const code = self.readCharCode(data[i..]) orelse {
                i += 1;
                continue;
            };

            i += code.bytes_consumed;

            // Check for multi-character mapping first (ligatures)
            if (self.cmap_multi.get(code.value)) |utf8_str| {
                try writer.writeAll(utf8_str);
                continue;
            }

            // Look up in CMap ranges first
            var codepoint = self.lookupCMap(code.value);

            // If no CMap mapping, try CFF lookup if available
            if (codepoint == null) {
                if (self.cff_parser) |*cff_p| {
                    const gid = @as(u16, @intCast(code.value & 0xFFFF));
                    if (cff_p.getGlyphName(gid)) |name| {
                        if (agl.glyphNameToUnicode(name)) |u| {
                            codepoint = u;
                        }
                    }
                }
            }

            // If no CMap mapping, try Identity interpretation
            if (codepoint == null) {
                // For Identity-H/Identity-V, the code might be UTF-16BE
                if (code.bytes_consumed == 2) {
                    const potential_unicode = code.value;
                    // Check if it's a valid Unicode codepoint
                    if (potential_unicode > 0 and potential_unicode <= 0x10FFFF) {
                        // Check if it's a surrogate pair (UTF-16)
                        if (potential_unicode >= 0xD800 and potential_unicode <= 0xDBFF) {
                            // High surrogate - need to read low surrogate
                            if (i + 2 <= data.len) {
                                const low: u32 = (@as(u32, data[i]) << 8) | data[i + 1];
                                if (low >= 0xDC00 and low <= 0xDFFF) {
                                    // Valid surrogate pair
                                    codepoint = 0x10000 + ((potential_unicode - 0xD800) << 10) + (low - 0xDC00);
                                    i += 2;
                                }
                            }
                        } else if (potential_unicode < 0xD800 or potential_unicode > 0xDFFF) {
                            // Not a surrogate - direct BMP character
                            codepoint = potential_unicode;
                        }
                    }
                }
            }

            const final_codepoint = codepoint orelse code.value;

            if (final_codepoint == 0) {
                try writer.writeByte(' ');
            } else if (final_codepoint <= 0x10FFFF) {
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(@intCast(final_codepoint), &buf) catch 1;
                try writer.writeAll(buf[0..len]);
            } else {
                // Invalid codepoint
                try writer.writeByte(' ');
            }
        }
    }

    fn readCharCode(self: *const FontEncoding, data: []const u8) ?struct { value: u32, bytes_consumed: u8 } {
        if (data.len == 0) return null;

        // For simple fonts, 1 byte
        if (!self.is_cid or self.bytes_per_char == 1) {
            return .{ .value = data[0], .bytes_consumed = 1 };
        }

        // For CID fonts, always read bytes_per_char bytes
        if (self.bytes_per_char == 2 and data.len >= 2) {
            const code = (@as(u32, data[0]) << 8) | data[1];
            return .{ .value = code, .bytes_consumed = 2 };
        }

        // Fall back to 1 byte only if we don't have enough data
        return .{ .value = data[0], .bytes_consumed = 1 };
    }

    fn codeInRanges(self: *const FontEncoding, code: u32) bool {
        if (self.cmap_hash.contains(code)) return true;
        return self.binarySearchRange(code) != null;
    }

    fn lookupCMap(self: *const FontEncoding, code: u32) ?u32 {
        // Fast O(1) lookup in hash map first (for bfchar entries)
        if (self.cmap_hash.get(code)) |dst| {
            return dst;
        }
        // Binary search through sorted ranges (for bfrange entries)
        if (self.binarySearchRange(code)) |range| {
            // Untrusted ranges can map past maxInt(u32): no mapping then.
            return std.math.add(u32, range.dst_start, code - range.src_start) catch null;
        }
        return null;
    }

    /// Binary search for a range containing the given code.
    /// Ranges must be sorted by src_start (done during parsing).
    fn binarySearchRange(self: *const FontEncoding, code: u32) ?CMapRange {
        const ranges = self.cmap_ranges;
        if (ranges.len == 0) return null;

        var left: usize = 0;
        var right: usize = ranges.len;

        while (left < right) {
            const mid = left + (right - left) / 2;
            const range = ranges[mid];

            if (code < range.src_start) {
                right = mid;
            } else if (code > range.src_end) {
                left = mid + 1;
            } else {
                // code is within this range
                if (range.is_range) {
                    return range;
                }
                return null;
            }
        }
        return null;
    }
};

/// Parse font encoding from font dictionary
pub fn parseFontEncoding(
    allocator: std.mem.Allocator,
    font_dict: Object.Dict,
    resolve_fn: *const fn (ctx: *const anyopaque, Object) Object,
    resolve_ctx: *const anyopaque,
) !FontEncoding {
    var encoding = FontEncoding.init(allocator);

    // Detect font type first
    const subtype = font_dict.getName("Subtype");
    const is_type0 = subtype != null and std.mem.eql(u8, subtype.?, "Type0");

    // For Type0 (composite) fonts, check DescendantFonts
    if (is_type0) {
        encoding.is_cid = true;
        encoding.is_composite = true;
        encoding.bytes_per_char = 2;

        // Parse CMap encoding for Type0 fonts
        if (font_dict.get("Encoding")) |enc_obj| {
            const resolved = resolve_fn(resolve_ctx, enc_obj);
            switch (resolved) {
                .name => |name| applyPredefinedCMap(&encoding, name),
                .stream => |stream| try parseToUnicodeCMap(allocator, stream, &encoding),
                else => {},
            }
        }

        // Get CIDFont from DescendantFonts array
        if (font_dict.getArray("DescendantFonts")) |descendants| {
            if (descendants.len > 0) {
                const cid_font_obj = resolve_fn(resolve_ctx, descendants[0]);
                if (cid_font_obj == .dict) {
                    const cid_font = cid_font_obj.dict;

                    // Parse CIDSystemInfo
                    parseCIDSystemInfo(cid_font, resolve_fn, resolve_ctx, &encoding);

                    // Check CIDFont subtype for additional info
                    const cid_subtype = cid_font.getName("Subtype");
                    if (cid_subtype) |cst| {
                        if (std.mem.eql(u8, cst, "CIDFontType2")) {
                            // TrueType-based CID font - parse CIDToGIDMap
                            try parseCIDToGIDMap(allocator, cid_font, resolve_fn, resolve_ctx, &encoding);
                        }
                    }

                    // Check for ToUnicode in CIDFont (rare but possible)
                    if (encoding.cmap_ranges.len == 0 and encoding.cmap_hash.count() == 0) {
                        if (cid_font.get("ToUnicode")) |tounicode| {
                            const tu_resolved = resolve_fn(resolve_ctx, tounicode);
                            if (tu_resolved == .stream) {
                                try parseToUnicodeCMap(allocator, tu_resolved.stream, &encoding);
                            }
                        }
                    }
                }
            }
        }
    }

    // Check for ToUnicode CMap (highest priority for all fonts). Metrics and
    // widths are still parsed below: text geometry needs them.
    var has_tounicode = false;
    if (font_dict.get("ToUnicode")) |tounicode| {
        const resolved = resolve_fn(resolve_ctx, tounicode);
        if (resolved == .stream) {
            try parseToUnicodeCMap(allocator, resolved.stream, &encoding);
            has_tounicode = true;
        }
    }

    // For non-Type0 fonts, check standard Encoding
    if (!is_type0) {
        if (!has_tounicode) if (font_dict.get("Encoding")) |enc| {
            const resolved = resolve_fn(resolve_ctx, enc);

            switch (resolved) {
                .name => |name| {
                    applyNamedEncoding(&encoding, name);
                },
                .dict => |dict| {
                    // Encoding dictionary with /BaseEncoding and /Differences
                    if (dict.getName("BaseEncoding")) |base| {
                        applyNamedEncoding(&encoding, base);
                    }

                    if (dict.getArray("Differences")) |diffs| {
                        try applyDifferences(&encoding, diffs);
                    }
                },
                else => {},
            }
        };

        // Check if it's a CID font type directly (rare without Type0 wrapper)
        if (subtype) |st| {
            if (std.mem.eql(u8, st, "CIDFontType0") or
                std.mem.eql(u8, st, "CIDFontType2"))
            {
                encoding.is_cid = true;
                encoding.is_composite = true;
                encoding.bytes_per_char = 2;
            }
        }
    }

    // Parse FontDescriptor for metrics
    try parseFontDescriptor(font_dict, resolve_fn, resolve_ctx, &encoding, !has_tounicode);

    // Type 3 glyph space is given by /FontMatrix.
    if (subtype) |st| {
        if (std.mem.eql(u8, st, "Type3")) {
            encoding.is_type3 = true;
            if (font_dict.get("FontMatrix")) |fm_obj| {
                const fm = resolve_fn(resolve_ctx, fm_obj);
                if (fm == .array and fm.array.len == 6) {
                    var m: [6]f64 = undefined;
                    var ok = true;
                    for (fm.array, 0..) |v, i| {
                        m[i] = getNumber(v) orelse blk: {
                            ok = false;
                            break :blk 0;
                        };
                    }
                    if (ok and m[0] != 0 and m[3] != 0) encoding.font_matrix = m;
                }
            }
            // Type 3 FontBBox is in glyph space; use it for ascent/descent.
            if (font_dict.get("FontBBox")) |bb_obj| {
                const bb = resolve_fn(resolve_ctx, bb_obj);
                if (bb == .array and bb.array.len == 4) {
                    const lly = getNumber(bb.array[1]) orelse 0;
                    const ury = getNumber(bb.array[3]) orelse 0;
                    if (ury > lly) {
                        encoding.metrics.ascender = ury;
                        encoding.metrics.descender = lly;
                    } else {
                        // Empty FontBBox (common in dvips output): unknown.
                        encoding.metrics.ascender = 0;
                        encoding.metrics.descender = 0;
                    }
                }
            }
        }
    }
    if (font_dict.getName("BaseFont")) |base| {
        encoding.std14_family = std14.familyFor(base);
    }

    // Parse glyph widths
    try parseWidths(allocator, font_dict, resolve_fn, resolve_ctx, &encoding);

    // For Type0 fonts, also check DescendantFonts for widths
    if (is_type0) {
        if (font_dict.getArray("DescendantFonts")) |descendants| {
            if (descendants.len > 0) {
                const cid_font_obj = resolve_fn(resolve_ctx, descendants[0]);
                if (cid_font_obj == .dict) {
                    try parseCIDWidths(allocator, cid_font_obj.dict, resolve_fn, resolve_ctx, &encoding);
                    try parseFontDescriptor(cid_font_obj.dict, resolve_fn, resolve_ctx, &encoding, !has_tounicode);
                }
            }
        }
    }

    return encoding;
}

/// Parse FontDescriptor for font metrics
/// `parse_program` loads an embedded CFF program for glyph-name decoding. It
/// is off when a ToUnicode map exists: that map decides the text, and codes it
/// leaves out are not glyph ids in a simple font.
fn parseFontDescriptor(font_dict: Object.Dict, resolve_fn: *const fn (ctx: *const anyopaque, Object) Object, resolve_ctx: *const anyopaque, encoding: *FontEncoding, parse_program: bool) !void {
    const fd_obj = font_dict.get("FontDescriptor") orelse return;
    const resolved = resolve_fn(resolve_ctx, fd_obj);
    if (resolved != .dict) return;

    const fd = resolved.dict;

    // Parse metrics
    if (fd.getNumber("Ascent")) |v| encoding.metrics.ascender = v;
    if (fd.getNumber("Descent")) |v| encoding.metrics.descender = v;
    if (fd.getNumber("CapHeight")) |v| encoding.metrics.cap_height = v;
    if (fd.getNumber("XHeight")) |v| encoding.metrics.x_height = v;
    if (fd.getNumber("ItalicAngle")) |v| encoding.metrics.italic_angle = v;
    if (fd.getNumber("MissingWidth")) |v| encoding.metrics.missing_width = v;

    // Parse FontBBox
    if (fd.getArray("FontBBox")) |bbox_arr| {
        if (bbox_arr.len >= 4) {
            for (0..4) |i| {
                if (getNumber(bbox_arr[i])) |v| {
                    encoding.metrics.bbox[i] = v;
                }
            }
        }
    }

    // Parse FontFile3 (CFF)
    if (!parse_program) return;
    if (fd.get("FontFile3")) |ff3_obj| {
        const resolved_ff3 = resolve_fn(resolve_ctx, ff3_obj);
        if (resolved_ff3 == .stream) {
            const stream = resolved_ff3.stream;
            const subtype = stream.dict.getName("Subtype");
            // Check if it's CFF (Type1C or CIDFontType0C)
            if (subtype) |st| {
                if (std.mem.eql(u8, st, "Type1C") or std.mem.eql(u8, st, "CIDFontType0C")) {
                    const data = decompress.decompressStream(
                        encoding.allocator,
                        stream.data,
                        stream.dict.get("Filter"),
                        stream.dict.get("DecodeParms"),
                    ) catch null;

                    if (data) |d| {
                        encoding.cff_data = d;
                        if (cff.CffParser.init(encoding.allocator, d)) |parser_inst| {
                            encoding.cff_parser = parser_inst;
                        } else |_| {
                            // If parsing fails, we still own the data so keep cff_data set to free it later
                            // but cff_parser remains null
                        }
                    }
                }
            }
        }
    }
}

/// Parse /Widths array for simple fonts
fn parseWidths(allocator: std.mem.Allocator, font_dict: Object.Dict, resolve_fn: *const fn (ctx: *const anyopaque, Object) Object, resolve_ctx: *const anyopaque, encoding: *FontEncoding) !void {
    _ = allocator;

    // Get FirstChar and LastChar
    const first_char: u16 = if (font_dict.getNumber("FirstChar")) |v|
        @intFromFloat(@max(0, @min(255, v)))
    else
        0;
    const last_char: u16 = if (font_dict.getNumber("LastChar")) |v|
        @intFromFloat(@max(0, @min(255, v)))
    else
        255;

    encoding.widths.first_char = first_char;
    encoding.widths.last_char = last_char;

    // Parse Widths array (may be an indirect object)
    const widths_obj = if (font_dict.get("Widths")) |w| resolve_fn(resolve_ctx, w) else Object{ .null = {} };
    if (widths_obj == .array) {
        const widths_arr = widths_obj.array;
        encoding.has_widths = true;
        for (widths_arr, 0..) |w, i| {
            const char_code = first_char + @as(u16, @intCast(i));
            if (char_code > 255) break;

            if (getNumber(w)) |width| {
                encoding.widths.simple_widths[char_code] = width;
            }
        }
    }
}

/// Parse /W and /DW for CID fonts
fn parseCIDWidths(allocator: std.mem.Allocator, cid_font: Object.Dict, resolve_fn: *const fn (ctx: *const anyopaque, Object) Object, resolve_ctx: *const anyopaque, encoding: *FontEncoding) !void {

    // Default width
    if (cid_font.getNumber("DW")) |dw| {
        encoding.widths.default_width = dw;
    }

    // Width array /W (may be an indirect object)
    const w_obj = if (cid_font.get("W")) |w| resolve_fn(resolve_ctx, w) else return;
    if (w_obj != .array) return;
    const w_arr = w_obj.array;
    encoding.has_widths = true;

    var cid_widths: std.ArrayList(GlyphWidths.CIDWidthEntry) = .empty;
    errdefer cid_widths.deinit(allocator);

    var i: usize = 0;
    while (i < w_arr.len) {
        // Each entry is either:
        // c [w1 w2 w3 ...] - individual widths starting at CID c
        // c_first c_last w - range of CIDs with same width
        const first_obj = w_arr[i];
        const first_cid = getNumberU32(first_obj) orelse {
            i += 1;
            continue;
        };

        if (i + 1 >= w_arr.len) break;

        const second = w_arr[i + 1];
        switch (second) {
            .array => |arr| {
                // Individual widths
                for (arr, 0..) |w, j| {
                    const cid = std.math.add(u32, first_cid, std.math.cast(u32, j) orelse break) catch break;
                    if (getNumber(w)) |width| {
                        try cid_widths.append(allocator, .{
                            .cid_start = cid,
                            .cid_end = cid,
                            .width = width,
                        });
                    }
                }
                i += 2;
            },
            .integer, .real => {
                // Range: c_first c_last w
                if (i + 2 >= w_arr.len) break;
                const last_cid = getNumberU32(second) orelse {
                    i += 1;
                    continue;
                };
                const width = getNumber(w_arr[i + 2]) orelse {
                    i += 3;
                    continue;
                };
                try cid_widths.append(allocator, .{
                    .cid_start = first_cid,
                    .cid_end = last_cid,
                    .width = width,
                });
                i += 3;
            },
            else => {
                i += 1;
            },
        }
    }

    if (cid_widths.items.len > 0) {
        encoding.widths.cid_widths = try cid_widths.toOwnedSlice(allocator);
    }
}

/// Parse CIDSystemInfo from CIDFont dictionary
fn parseCIDSystemInfo(cid_font: Object.Dict, resolve_fn: *const fn (ctx: *const anyopaque, Object) Object, resolve_ctx: *const anyopaque, encoding: *FontEncoding) void {
    const csi_obj = cid_font.get("CIDSystemInfo") orelse return;
    const resolved = resolve_fn(resolve_ctx, csi_obj);
    if (resolved != .dict) return;

    const csi = resolved.dict;

    if (csi.getString("Registry")) |registry| {
        encoding.cid_system_info.registry = registry;
    }
    if (csi.getString("Ordering")) |ordering| {
        encoding.cid_system_info.ordering = ordering;
    }
    if (csi.getNumber("Supplement")) |supplement| {
        encoding.cid_system_info.supplement = std.math.lossyCast(i32, supplement);
    }
}

/// Parse CIDToGIDMap from CIDFont dictionary
fn parseCIDToGIDMap(allocator: std.mem.Allocator, cid_font: Object.Dict, resolve_fn: *const fn (ctx: *const anyopaque, Object) Object, resolve_ctx: *const anyopaque, encoding: *FontEncoding) !void {
    const map_obj = cid_font.get("CIDToGIDMap") orelse return;
    const resolved = resolve_fn(resolve_ctx, map_obj);

    switch (resolved) {
        .name => |name| {
            if (std.mem.eql(u8, name, "Identity")) {
                encoding.cid_to_gid_map.mapping = .identity;
            }
        },
        .stream => |stream| {
            // Parse the stream - each entry is a 2-byte big-endian GID
            const data = decompress.decompressStream(
                allocator,
                stream.data,
                stream.dict.get("Filter"),
                stream.dict.get("DecodeParms"),
            ) catch return;

            // Convert to u16 array
            const num_entries = data.len / 2;
            const gid_map = try allocator.alloc(u16, num_entries);

            for (0..num_entries) |i| {
                gid_map[i] = (@as(u16, data[i * 2]) << 8) | data[i * 2 + 1];
            }

            allocator.free(data);
            encoding.cid_to_gid_map.mapping = .{ .stream_map = gid_map };
        },
        else => {},
    }
}

fn getNumber(obj: Object) ?f64 {
    return switch (obj) {
        .integer => |i| @floatFromInt(i),
        .real => |r| r,
        else => null,
    };
}

fn getNumberU32(obj: Object) ?u32 {
    return switch (obj) {
        .integer => |i| std.math.cast(u32, i),
        .real => |r| if (r >= 0 and r <= std.math.maxInt(u32)) @intFromFloat(r) else null,
        else => null,
    };
}

/// Apply predefined CMap encoding for CID fonts
fn applyPredefinedCMap(encoding: *FontEncoding, name: []const u8) void {
    // Detect vertical writing mode from CMap name suffix
    // Names ending in "-V" indicate vertical writing (WMode=1)
    if (name.len >= 2 and name[name.len - 2] == '-' and name[name.len - 1] == 'V') {
        encoding.wmode = 1;
    }

    // Identity CMaps - CID = Unicode (common for CJK fonts with ToUnicode)
    if (std.mem.eql(u8, name, "Identity-H") or std.mem.eql(u8, name, "Identity-V")) {
        // Identity mapping: the character codes are CIDs
        // Actual Unicode comes from ToUnicode CMap
        encoding.bytes_per_char = 2;
        return;
    }

    // Horizontal variants (commonly used)
    if (std.mem.eql(u8, name, "UniGB-UCS2-H") or
        std.mem.eql(u8, name, "UniCNS-UCS2-H") or
        std.mem.eql(u8, name, "UniJIS-UCS2-H") or
        std.mem.eql(u8, name, "UniKS-UCS2-H"))
    {
        // These map CID directly to Unicode - identity-like
        encoding.bytes_per_char = 2;
        return;
    }

    // Vertical variants
    if (std.mem.eql(u8, name, "UniGB-UCS2-V") or
        std.mem.eql(u8, name, "UniCNS-UCS2-V") or
        std.mem.eql(u8, name, "UniJIS-UCS2-V") or
        std.mem.eql(u8, name, "UniKS-UCS2-V"))
    {
        encoding.bytes_per_char = 2;
        return;
    }

    // UTF-16 variants (horizontal and vertical)
    if (std.mem.eql(u8, name, "UniGB-UTF16-H") or
        std.mem.eql(u8, name, "UniCNS-UTF16-H") or
        std.mem.eql(u8, name, "UniJIS-UTF16-H") or
        std.mem.eql(u8, name, "UniKS-UTF16-H") or
        std.mem.eql(u8, name, "UniGB-UTF16-V") or
        std.mem.eql(u8, name, "UniCNS-UTF16-V") or
        std.mem.eql(u8, name, "UniJIS-UTF16-V") or
        std.mem.eql(u8, name, "UniKS-UTF16-V"))
    {
        encoding.bytes_per_char = 2;
        return;
    }

    // Default for unknown predefined CMaps - assume 2-byte
    encoding.bytes_per_char = 2;
}

pub fn applyNamedEncoding(encoding: *FontEncoding, name: []const u8) void {
    if (std.mem.eql(u8, name, "WinAnsiEncoding")) {
        encoding.codepoint_map = win_ansi_encoding;
    } else if (std.mem.eql(u8, name, "MacRomanEncoding")) {
        encoding.codepoint_map = mac_roman_encoding;
    } else if (std.mem.eql(u8, name, "StandardEncoding")) {
        encoding.codepoint_map = standard_encoding;
    } else if (std.mem.eql(u8, name, "PDFDocEncoding")) {
        encoding.codepoint_map = pdf_doc_encoding;
    }
    // MacExpertEncoding omitted - rarely used
}

pub fn applyDifferences(encoding: *FontEncoding, diffs: []Object) !void {
    var code: u16 = 0;

    for (diffs) |item| {
        switch (item) {
            .integer => |i| {
                code = @intCast(@max(0, @min(255, i)));
            },
            .name => |name| {
                if (code < 256) {
                    encoding.codepoint_map[code] = glyphNameToUnicode(name);
                    code += 1;
                }
            },
            else => {},
        }
    }
}

/// Parse ToUnicode CMap stream
pub fn parseToUnicodeCMap(allocator: std.mem.Allocator, stream: Object.Stream, encoding: *FontEncoding) !void {
    // Decompress stream
    const data = decompress.decompressStream(
        allocator,
        stream.data,
        stream.dict.get("Filter"),
        stream.dict.get("DecodeParms"),
    ) catch return;
    defer allocator.free(data);

    var ranges: std.ArrayList(FontEncoding.CMapRange) = .empty;
    errdefer ranges.deinit(allocator);

    var pos: usize = 0;

    while (pos < data.len) {
        // Skip whitespace and comments
        while (pos < data.len and (isWhitespace(data[pos]) or data[pos] == '%')) {
            if (data[pos] == '%') {
                while (pos < data.len and data[pos] != '\n') pos += 1;
            } else {
                pos += 1;
            }
        }

        if (pos >= data.len) break;

        // Look for WMode definition: /WMode 1 def
        if (matchAt(data, pos, "/WMode")) {
            pos += 6;
            skipWhitespace(data, &pos);
            if (pos < data.len and data[pos] >= '0' and data[pos] <= '9') {
                encoding.wmode = data[pos] - '0';
            }
            pos += 1;
            continue;
        }

        // Look for "beginbfchar" or "beginbfrange"
        if (matchAt(data, pos, "beginbfchar")) {
            pos += 11;
            try parseBfChar(allocator, data, &pos, &ranges, encoding);
        } else if (matchAt(data, pos, "beginbfrange")) {
            pos += 12;
            try parseBfRange(allocator, data, &pos, &ranges, encoding);
        } else {
            pos += 1;
        }
    }

    // Sort ranges by src_start for binary search
    const owned_ranges = try ranges.toOwnedSlice(allocator);
    std.mem.sort(FontEncoding.CMapRange, owned_ranges, {}, struct {
        fn lessThan(_: void, a: FontEncoding.CMapRange, b: FontEncoding.CMapRange) bool {
            return a.src_start < b.src_start;
        }
    }.lessThan);
    encoding.cmap_ranges = owned_ranges;

    if (encoding.cmap_ranges.len > 0 or encoding.cmap_hash.count() > 0) {
        encoding.is_cid = true;
    }
}

fn parseBfChar(allocator: std.mem.Allocator, data: []const u8, pos: *usize, _: *std.ArrayList(FontEncoding.CMapRange), encoding: *FontEncoding) !void {
    while (pos.* < data.len) {
        skipWhitespace(data, pos);

        if (matchAt(data, pos.*, "endbfchar")) {
            pos.* += 9;
            return;
        }
        // Any other end* keyword (endcmap, endbfrange, ...) closes a
        // malformed section; skipToNextEntry stops there without progress.
        if (matchAt(data, pos.*, "end")) return;

        // Parse source code: <XXXX>
        const src = parseHexToken(data, pos) orelse {
            skipToNextEntry(data, pos);
            continue;
        };

        skipWhitespace(data, pos);

        // Parse destination: <XXXX> (Unicode) - can be multi-byte for ligatures
        var dst_buf: [16]u8 = undefined;
        const dst_result = parseHexTokenRaw(data, pos, &dst_buf) orelse {
            skipToNextEntry(data, pos);
            continue;
        };

        // Check if this is a multi-character mapping (> 2 bytes = multiple UTF-16BE code units)
        if (dst_result.byte_count > 2) {
            // Multi-character mapping (ligatures like fi, fl, ffi, ffl)
            // Convert UTF-16BE to UTF-8 and store in cmap_multi
            const utf8_str = utf16beToUtf8(allocator, dst_buf[0..dst_result.byte_count]) catch continue;
            try encoding.cmap_multi.put(allocator, src, utf8_str);
        } else {
            // Single character mapping
            var dst: u32 = 0;
            for (dst_buf[0..dst_result.byte_count]) |b| {
                dst = (dst << 8) | b;
            }

            // For simple 1-byte codes, update the direct map
            if (src <= 255 and dst <= 0x10FFFF) {
                encoding.codepoint_map[@intCast(src)] = @intCast(dst);
            }

            // Add to hash map for O(1) lookup
            try encoding.cmap_hash.put(allocator, src, dst);
        }
    }
}

fn parseBfRange(allocator: std.mem.Allocator, data: []const u8, pos: *usize, ranges: *std.ArrayList(FontEncoding.CMapRange), encoding: *FontEncoding) !void {
    while (pos.* < data.len) {
        skipWhitespace(data, pos);

        if (matchAt(data, pos.*, "endbfrange")) {
            pos.* += 10;
            return;
        }
        // See parseBfChar: another end* keyword ends a malformed section.
        if (matchAt(data, pos.*, "end")) return;

        // Parse: <start> <end> <dst_start> or <start> <end> [array]
        const src_start = parseHexToken(data, pos) orelse {
            // Can't parse - skip to next line or next '<'
            skipToNextEntry(data, pos);
            continue;
        };
        skipWhitespace(data, pos);
        const src_end = parseHexToken(data, pos) orelse {
            skipToNextEntry(data, pos);
            continue;
        };
        skipWhitespace(data, pos);

        // Destination can be a hex value or an array
        if (pos.* < data.len and data[pos.*] == '<') {
            const dst_start = parseHexToken(data, pos) orelse {
                skipToNextEntry(data, pos);
                continue;
            };
            try ranges.append(allocator, .{
                .src_start = src_start,
                .src_end = src_end,
                .dst_start = dst_start,
                .is_range = true,
            });
        } else if (pos.* < data.len and data[pos.*] == '[') {
            // Array of mappings - add to hash map for O(1) lookup
            pos.* += 1;
            var src = src_start;
            while (src <= src_end and pos.* < data.len) {
                skipWhitespace(data, pos);
                if (pos.* < data.len and data[pos.*] == ']') {
                    pos.* += 1;
                    break;
                }
                const dst = parseHexToken(data, pos) orelse break;
                // Add to hash map instead of ranges
                try encoding.cmap_hash.put(allocator, src, dst);
                if (src == std.math.maxInt(u32)) break;
                src += 1;
            }
        } else {
            // Unknown format - skip to next entry
            skipToNextEntry(data, pos);
        }
    }
}

fn parseHexToken(data: []const u8, pos: *usize) ?u32 {
    if (pos.* >= data.len or data[pos.*] != '<') return null;
    pos.* += 1;

    var value: u32 = 0;

    while (pos.* < data.len and data[pos.*] != '>') {
        const c = data[pos.*];
        pos.* += 1;

        const nibble: u4 = if (c >= '0' and c <= '9')
            @truncate(c - '0')
        else if (c >= 'A' and c <= 'F')
            @truncate(c - 'A' + 10)
        else if (c >= 'a' and c <= 'f')
            @truncate(c - 'a' + 10)
        else
            continue;

        value = (value << 4) | nibble;
    }

    if (pos.* < data.len and data[pos.*] == '>') {
        pos.* += 1;
    }

    return value;
}

/// Parse a hex token and return the raw bytes plus the byte count
/// Returns null if no valid hex token found
fn parseHexTokenRaw(data: []const u8, pos: *usize, out_buf: *[16]u8) ?struct { byte_count: usize } {
    if (pos.* >= data.len or data[pos.*] != '<') return null;
    pos.* += 1;

    var byte_count: usize = 0;
    var nibble_count: usize = 0;
    var current_byte: u8 = 0;

    while (pos.* < data.len and data[pos.*] != '>') {
        const c = data[pos.*];
        pos.* += 1;

        const nibble: u4 = if (c >= '0' and c <= '9')
            @truncate(c - '0')
        else if (c >= 'A' and c <= 'F')
            @truncate(c - 'A' + 10)
        else if (c >= 'a' and c <= 'f')
            @truncate(c - 'a' + 10)
        else
            continue;

        if (nibble_count % 2 == 0) {
            current_byte = @as(u8, nibble) << 4;
        } else {
            current_byte |= nibble;
            if (byte_count < out_buf.len) {
                out_buf[byte_count] = current_byte;
                byte_count += 1;
            }
        }
        nibble_count += 1;
    }

    // Handle odd nibble count (implicit trailing 0)
    if (nibble_count % 2 == 1 and byte_count < out_buf.len) {
        out_buf[byte_count] = current_byte;
        byte_count += 1;
    }

    if (pos.* < data.len and data[pos.*] == '>') {
        pos.* += 1;
    }

    return .{ .byte_count = byte_count };
}

/// Decode UTF-16BE bytes to UTF-8
fn utf16beToUtf8(allocator: std.mem.Allocator, utf16_bytes: []const u8) ![]u8 {
    var utf8_list: std.ArrayList(u8) = .empty;
    errdefer utf8_list.deinit(allocator);

    var i: usize = 0;
    while (i + 1 < utf16_bytes.len) {
        const code_unit: u16 = (@as(u16, utf16_bytes[i]) << 8) | utf16_bytes[i + 1];
        i += 2;

        var codepoint: u21 = undefined;

        // Check for surrogate pairs
        if (code_unit >= 0xD800 and code_unit <= 0xDBFF) {
            // High surrogate - read low surrogate
            if (i + 1 < utf16_bytes.len) {
                const low: u16 = (@as(u16, utf16_bytes[i]) << 8) | utf16_bytes[i + 1];
                if (low >= 0xDC00 and low <= 0xDFFF) {
                    codepoint = 0x10000 + (@as(u21, code_unit - 0xD800) << 10) + (low - 0xDC00);
                    i += 2;
                } else {
                    codepoint = 0xFFFD; // Replacement character
                }
            } else {
                codepoint = 0xFFFD;
            }
        } else if (code_unit >= 0xDC00 and code_unit <= 0xDFFF) {
            // Orphan low surrogate
            codepoint = 0xFFFD;
        } else {
            codepoint = code_unit;
        }

        // Encode to UTF-8
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(codepoint, &buf) catch 1;
        try utf8_list.appendSlice(allocator, buf[0..len]);
    }

    return utf8_list.toOwnedSlice(allocator);
}

fn skipWhitespace(data: []const u8, pos: *usize) void {
    while (pos.* < data.len and isWhitespace(data[pos.*])) {
        pos.* += 1;
    }
}

/// Skip to next valid entry (newline or '<') when parsing fails.
/// Stops without progress at '<' and "end"; callers handle both.
fn skipToNextEntry(data: []const u8, pos: *usize) void {
    while (pos.* < data.len) {
        const c = data[pos.*];
        // Stop at newline or start of hex token
        if (c == '\n' or c == '\r' or c == '<') return;
        // Also stop if we hit "end" keyword
        if (matchAt(data, pos.*, "end")) return;
        pos.* += 1;
    }
}

fn matchAt(data: []const u8, pos: usize, needle: []const u8) bool {
    if (pos + needle.len > data.len) return false;
    return std.mem.eql(u8, data[pos..][0..needle.len], needle);
}

fn isWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0C or c == 0x00;
}

/// Map glyph name to Unicode (common subset)
fn glyphNameToUnicode(name: []const u8) u21 {
    if (agl.glyphNameToUnicode(name)) |u| {
        return u;
    }
    return 0;
}

// ============================================================================
// STANDARD ENCODING TABLES
// ============================================================================

pub const win_ansi_encoding = blk: {
    var table: [256]u21 = undefined;

    // ASCII range
    for (0..128) |i| {
        table[i] = @intCast(i);
    }

    // Windows-1252 extensions
    table[128] = 0x20AC; // Euro sign
    table[129] = 0;
    table[130] = 0x201A; // Single low-9 quotation mark
    table[131] = 0x0192; // Latin small letter f with hook
    table[132] = 0x201E; // Double low-9 quotation mark
    table[133] = 0x2026; // Horizontal ellipsis
    table[134] = 0x2020; // Dagger
    table[135] = 0x2021; // Double dagger
    table[136] = 0x02C6; // Modifier letter circumflex accent
    table[137] = 0x2030; // Per mille sign
    table[138] = 0x0160; // Latin capital letter S with caron
    table[139] = 0x2039; // Single left-pointing angle quotation mark
    table[140] = 0x0152; // Latin capital ligature OE
    table[141] = 0;
    table[142] = 0x017D; // Latin capital letter Z with caron
    table[143] = 0;
    table[144] = 0;
    table[145] = 0x2018; // Left single quotation mark
    table[146] = 0x2019; // Right single quotation mark
    table[147] = 0x201C; // Left double quotation mark
    table[148] = 0x201D; // Right double quotation mark
    table[149] = 0x2022; // Bullet
    table[150] = 0x2013; // En dash
    table[151] = 0x2014; // Em dash
    table[152] = 0x02DC; // Small tilde
    table[153] = 0x2122; // Trade mark sign
    table[154] = 0x0161; // Latin small letter s with caron
    table[155] = 0x203A; // Single right-pointing angle quotation mark
    table[156] = 0x0153; // Latin small ligature oe
    table[157] = 0;
    table[158] = 0x017E; // Latin small letter z with caron
    table[159] = 0x0178; // Latin capital letter Y with diaeresis

    // Latin-1 Supplement (160-255)
    for (160..256) |i| {
        table[i] = @intCast(i);
    }

    break :blk table;
};

const mac_roman_encoding = blk: {
    var table: [256]u21 = undefined;

    // ASCII range
    for (0..128) |i| {
        table[i] = @intCast(i);
    }

    // Mac Roman extensions (128-255)
    const mac_ext = [_]u21{
        0x00C4, 0x00C5, 0x00C7, 0x00C9, 0x00D1, 0x00D6, 0x00DC, 0x00E1,
        0x00E0, 0x00E2, 0x00E4, 0x00E3, 0x00E5, 0x00E7, 0x00E9, 0x00E8,
        0x00EA, 0x00EB, 0x00ED, 0x00EC, 0x00EE, 0x00EF, 0x00F1, 0x00F3,
        0x00F2, 0x00F4, 0x00F6, 0x00F5, 0x00FA, 0x00F9, 0x00FB, 0x00FC,
        0x2020, 0x00B0, 0x00A2, 0x00A3, 0x00A7, 0x2022, 0x00B6, 0x00DF,
        0x00AE, 0x00A9, 0x2122, 0x00B4, 0x00A8, 0x2260, 0x00C6, 0x00D8,
        0x221E, 0x00B1, 0x2264, 0x2265, 0x00A5, 0x00B5, 0x2202, 0x2211,
        0x220F, 0x03C0, 0x222B, 0x00AA, 0x00BA, 0x03A9, 0x00E6, 0x00F8,
        0x00BF, 0x00A1, 0x00AC, 0x221A, 0x0192, 0x2248, 0x2206, 0x00AB,
        0x00BB, 0x2026, 0x00A0, 0x00C0, 0x00C3, 0x00D5, 0x0152, 0x0153,
        0x2013, 0x2014, 0x201C, 0x201D, 0x2018, 0x2019, 0x00F7, 0x25CA,
        0x00FF, 0x0178, 0x2044, 0x20AC, 0x2039, 0x203A, 0xFB01, 0xFB02,
        0x2021, 0x00B7, 0x201A, 0x201E, 0x2030, 0x00C2, 0x00CA, 0x00C1,
        0x00CB, 0x00C8, 0x00CD, 0x00CE, 0x00CF, 0x00CC, 0x00D3, 0x00D4,
        0xF8FF, 0x00D2, 0x00DA, 0x00DB, 0x00D9, 0x0131, 0x02C6, 0x02DC,
        0x00AF, 0x02D8, 0x02D9, 0x02DA, 0x00B8, 0x02DD, 0x02DB, 0x02C7,
    };

    for (0..128) |i| {
        table[128 + i] = mac_ext[i];
    }

    break :blk table;
};

const standard_encoding = blk: {
    var table: [256]u21 = undefined;

    // Initialize all to 0
    for (&table) |*t| {
        t.* = 0;
    }

    // ASCII letters and digits
    for ('A'..('Z' + 1)) |i| {
        table[i] = @intCast(i);
    }
    for ('a'..('z' + 1)) |i| {
        table[i] = @intCast(i);
    }
    for ('0'..('9' + 1)) |i| {
        table[i] = @intCast(i);
    }

    // Common punctuation
    table[' '] = ' ';
    table['!'] = '!';
    table['"'] = '"';
    table['#'] = '#';
    table['$'] = '$';
    table['%'] = '%';
    table['&'] = '&';
    table['\''] = 0x2019; // quoteright
    table['('] = '(';
    table[')'] = ')';
    table['*'] = '*';
    table['+'] = '+';
    table[','] = ',';
    table['-'] = '-';
    table['.'] = '.';
    table['/'] = '/';
    table[':'] = ':';
    table[';'] = ';';
    table['<'] = '<';
    table['='] = '=';
    table['>'] = '>';
    table['?'] = '?';
    table['@'] = '@';
    table['['] = '[';
    table['\\'] = '\\';
    table[']'] = ']';
    table['^'] = '^';
    table['_'] = '_';
    table['`'] = 0x2018; // quoteleft
    table['{'] = '{';
    table['|'] = '|';
    table['}'] = '}';
    table['~'] = '~';

    break :blk table;
};

const pdf_doc_encoding = blk: {
    var table: [256]u21 = undefined;

    // Start with WinAnsi
    table = win_ansi_encoding;

    // PDFDocEncoding differs in a few places
    table[0x18] = 0x02D8; // breve
    table[0x19] = 0x02C7; // caron
    table[0x1A] = 0x02C6; // circumflex
    table[0x1B] = 0x02D9; // dotaccent
    table[0x1C] = 0x02DD; // hungarumlaut
    table[0x1D] = 0x02DB; // ogonek
    table[0x1E] = 0x02DA; // ring
    table[0x1F] = 0x02DC; // tilde

    break :blk table;
};

// ============================================================================
// TESTS
// ============================================================================

test "WinAnsi decode ASCII" {
    var enc = FontEncoding.init(std.testing.allocator);
    defer enc.deinit();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);

    try enc.decode("Hello", compat.arrayListWriter(&output, std.testing.allocator));
    try std.testing.expectEqualStrings("Hello", output.items);
}

test "WinAnsi decode extended" {
    var enc = FontEncoding.init(std.testing.allocator);
    defer enc.deinit();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);

    // 0x93 = left double quote, 0x94 = right double quote
    try enc.decode(&[_]u8{ 0x93, 'H', 'i', 0x94 }, compat.arrayListWriter(&output, std.testing.allocator));

    // Should be "Hi" with smart quotes
    try std.testing.expectEqualStrings("\xe2\x80\x9cHi\xe2\x80\x9d", output.items);
}

test "glyph name to unicode" {
    try std.testing.expectEqual(@as(u21, 'A'), glyphNameToUnicode("A"));
    try std.testing.expectEqual(@as(u21, 0x2022), glyphNameToUnicode("bullet"));
    try std.testing.expectEqual(@as(u21, 0xFB01), glyphNameToUnicode("fi"));
    try std.testing.expectEqual(@as(u21, 0x0041), glyphNameToUnicode("uni0041"));
}

test "CID font decode UTF-16BE" {
    var enc = FontEncoding.init(std.testing.allocator);
    defer enc.deinit();

    enc.is_cid = true;
    enc.bytes_per_char = 2;

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);

    // UTF-16BE for "A" (0x0041)
    try enc.decode(&[_]u8{ 0x00, 0x41 }, compat.arrayListWriter(&output, std.testing.allocator));
    try std.testing.expectEqualStrings("A", output.items);
}

test "CID font decode CJK character" {
    var enc = FontEncoding.init(std.testing.allocator);
    defer enc.deinit();

    enc.is_cid = true;
    enc.bytes_per_char = 2;

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);

    // UTF-16BE for Chinese character "中" (U+4E2D)
    try enc.decode(&[_]u8{ 0x4E, 0x2D }, compat.arrayListWriter(&output, std.testing.allocator));
    // Should output UTF-8 encoding of U+4E2D = 0xE4 0xB8 0xAD
    try std.testing.expectEqualStrings("中", output.items);
}

test "CID font with CMap ranges" {
    var enc = FontEncoding.init(std.testing.allocator);

    // Add a CMap range mapping 0x0001-0x0003 to 'A'-'C'
    const ranges = try std.testing.allocator.alloc(FontEncoding.CMapRange, 1);
    ranges[0] = .{
        .src_start = 0x0001,
        .src_end = 0x0003,
        .dst_start = 'A',
        .is_range = true,
    };
    enc.cmap_ranges = ranges;
    enc.is_cid = true;
    enc.bytes_per_char = 2;

    defer enc.deinit();

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);

    // Character code 0x0002 should map to 'B'
    try enc.decode(&[_]u8{ 0x00, 0x02 }, compat.arrayListWriter(&output, std.testing.allocator));
    try std.testing.expectEqualStrings("B", output.items);
}

test "CID font decode surrogate pairs" {
    var enc = FontEncoding.init(std.testing.allocator);
    defer enc.deinit();

    enc.is_cid = true;
    enc.bytes_per_char = 2;

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);

    // UTF-16BE surrogate pair for U+1F600 (😀)
    // High surrogate: 0xD83D, Low surrogate: 0xDE00
    try enc.decode(&[_]u8{ 0xD8, 0x3D, 0xDE, 0x00 }, compat.arrayListWriter(&output, std.testing.allocator));
    // Should output UTF-8 encoding of U+1F600 = 0xF0 0x9F 0x98 0x80
    try std.testing.expectEqualStrings("😀", output.items);
}

test "MacRoman encoding" {
    var enc = FontEncoding.init(std.testing.allocator);
    defer enc.deinit();

    // Apply MacRoman encoding
    applyNamedEncoding(&enc, "MacRomanEncoding");

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);

    // 0xCA in MacRoman is a non-breaking space
    try enc.decode(&[_]u8{0xCA}, compat.arrayListWriter(&output, std.testing.allocator));
    try std.testing.expectEqual(@as(usize, 2), output.items.len); // UTF-8 NBSP is 2 bytes
}

test "encoding differences array" {
    var enc = FontEncoding.init(std.testing.allocator);
    defer enc.deinit();

    // Simulate a /Differences array that maps code 65 to 'B' instead of 'A'
    enc.codepoint_map[65] = 'B';

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);

    try enc.decode(&[_]u8{65}, compat.arrayListWriter(&output, std.testing.allocator));
    try std.testing.expectEqualStrings("B", output.items);
}

test "CID identity mapping" {
    var enc = FontEncoding.init(std.testing.allocator);
    defer enc.deinit();

    enc.is_cid = true;
    enc.bytes_per_char = 2;
    // No CMap ranges - should use identity mapping (UTF-16BE)

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);

    // 0x0041 = 'A' in Unicode
    try enc.decode(&[_]u8{ 0x00, 0x41 }, compat.arrayListWriter(&output, std.testing.allocator));
    try std.testing.expectEqualStrings("A", output.items);
}

test "CMap range mapping" {
    var enc = FontEncoding.init(std.testing.allocator);
    defer enc.deinit();

    enc.is_cid = true;
    enc.bytes_per_char = 2;

    // Add a range: codes 0x0100-0x0102 map to 'X', 'Y', 'Z'
    var ranges: std.ArrayList(FontEncoding.CMapRange) = .empty;
    try ranges.append(std.testing.allocator, .{ .src_start = 0x0100, .src_end = 0x0102, .dst_start = 'X', .is_range = true });
    enc.cmap_ranges = try ranges.toOwnedSlice(std.testing.allocator);

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(std.testing.allocator);

    try enc.decode(&[_]u8{ 0x01, 0x00 }, compat.arrayListWriter(&output, std.testing.allocator));
    try std.testing.expectEqualStrings("X", output.items);

    output.clearRetainingCapacity();
    try enc.decode(&[_]u8{ 0x01, 0x01 }, compat.arrayListWriter(&output, std.testing.allocator));
    try std.testing.expectEqualStrings("Y", output.items);

    output.clearRetainingCapacity();
    try enc.decode(&[_]u8{ 0x01, 0x02 }, compat.arrayListWriter(&output, std.testing.allocator));
    try std.testing.expectEqualStrings("Z", output.items);
}

test "glyph widths" {
    var widths = GlyphWidths.init(std.testing.allocator);
    defer widths.deinit();

    widths.first_char = 32;
    widths.last_char = 127;
    widths.simple_widths[65] = 750; // 'A'
    widths.simple_widths[32] = 250; // space

    try std.testing.expectEqual(@as(f64, 750), widths.getWidth(65));
    try std.testing.expectEqual(@as(f64, 250), widths.getWidth(32));
}

test "font metrics defaults" {
    const metrics = FontMetrics{};
    try std.testing.expectEqual(@as(f64, 800), metrics.ascender);
    try std.testing.expectEqual(@as(f64, -200), metrics.descender);
    try std.testing.expectEqual(@as(f64, 700), metrics.cap_height);
}

fn parseTestCMap(cmap: []const u8) !FontEncoding {
    var enc = FontEncoding.init(std.testing.allocator);
    errdefer enc.deinit();
    const stream = Object.Stream{ .dict = .{ .entries = &.{} }, .data = cmap };
    try parseToUnicodeCMap(std.testing.allocator, stream, &enc);
    return enc;
}

test "ToUnicode CMap with a foreign end keyword in a section terminates" {
    // Fuzz inputs (timeouts): a malformed entry before an end* keyword other
    // than the section's own left skipToNextEntry at "end" with no progress.
    const cases = [_][]const u8{
        "beginbfchar\n<01> x\nendcmap\n",
        "beginbfchar\nendbfrange\n",
        "beginbfchar\n<01>endcmap",
        "beginbfrange\n<01> <02> x\nendcmap\n",
        "beginbfrange\n<01> endbfchar",
        "beginbfrange\nx endcmap <01> <02> <0041> endbfrange",
    };
    for (cases) |cmap| {
        var enc = try parseTestCMap(cmap);
        enc.deinit();
    }

    // Well-formed sections around a malformed one still parse.
    var enc = try parseTestCMap("beginbfchar\n<01> <0041>\nendbfchar\n" ++
        "beginbfchar\n<02> x\nendcmap\n" ++
        "beginbfrange\n<03> <04> <0043>\nendbfrange\n");
    defer enc.deinit();
    try std.testing.expectEqual(@as(u32, 0x41), enc.cmap_hash.get(1).?);
    try std.testing.expectEqual(@as(usize, 1), enc.cmap_ranges.len);
}

test "ToUnicode bfrange array ending at 0xFFFFFFFF does not overflow" {
    var enc = try parseTestCMap("beginbfrange\n<FFFFFFFE> <FFFFFFFF> [<41> <42> <43>]\nendbfrange\n");
    defer enc.deinit();
    try std.testing.expectEqual(@as(u32, 0x42), enc.cmap_hash.get(0xFFFFFFFF).?);
}

test "ToUnicode bfrange destination past maxInt(u32) does not overflow" {
    var enc = try parseTestCMap("beginbfrange\n<01> <02> <FFFFFFFF>\nendbfrange\n");
    defer enc.deinit();
    try std.testing.expectEqual(@as(?u32, 0xFFFFFFFF), enc.lookupCMap(0x01));
    try std.testing.expectEqual(@as(?u32, null), enc.lookupCMap(0x02));
}

test "getNumberU32 rejects values outside u32" {
    // Fuzz input (encoding.zig:770): a /W entry above maxInt(u32) was @intCast.
    try std.testing.expectEqual(@as(?u32, null), getNumberU32(.{ .integer = 1 << 40 }));
    try std.testing.expectEqual(@as(?u32, null), getNumberU32(.{ .integer = -1 }));
    try std.testing.expectEqual(@as(?u32, null), getNumberU32(.{ .real = 1e20 }));
    try std.testing.expectEqual(@as(?u32, null), getNumberU32(.{ .real = std.math.nan(f64) }));
    try std.testing.expectEqual(@as(?u32, 7), getNumberU32(.{ .integer = 7 }));
    try std.testing.expectEqual(@as(?u32, 7), getNumberU32(.{ .real = 7.9 }));
}

test "CID /W array starting near maxInt(u32) does not overflow" {
    const resolve = struct {
        fn f(_: *const anyopaque, obj: Object) Object {
            return obj;
        }
    }.f;
    var widths = [_]Object{ .{ .integer = 500 }, .{ .integer = 600 } };
    var w = [_]Object{ .{ .integer = std.math.maxInt(u32) }, .{ .array = &widths } };
    var entries = [_]Object.Dict.Entry{.{ .key = "W", .value = .{ .array = &w } }};
    const dict = Object.Dict{ .entries = &entries };

    var enc = FontEncoding.init(std.testing.allocator);
    defer enc.deinit();
    const ctx: u8 = 0;
    try parseCIDWidths(std.testing.allocator, dict, &resolve, &ctx, &enc);
    try std.testing.expectEqual(@as(usize, 1), enc.widths.cid_widths.len);
}
