const std = @import("std");
const Allocator = std.mem.Allocator;
const agl = @import("agl.zig");

pub const CffError = error{
    InvalidHeader,
    TruncatedData,
    InvalidIndex,
    UnsupportedFeature,
    DictError,
    StackUnderflow,
    InvalidOperand,
};

pub const CffParser = struct {
    data: []const u8,
    allocator: Allocator,

    // Indices
    name_index: Index = undefined,
    top_dict_index: Index = undefined,
    string_index: Index = undefined,
    global_subr_index: Index = undefined,

    // Top DICT data
    charstrings_offset: usize = 0,
    charset_offset: usize = 0,
    encoding_offset: usize = 0,
    private_dict_offset: usize = 0,
    private_dict_size: usize = 0,

    // Parsed tables
    charsets: []u16 = &[_]u16{}, // Map GID -> SID/CID. 0 means .notdef
    charstrings_index: Index = undefined,

    // Standard strings (SIDs 0-390)
    const std_strings = @import("cff_std_strings.zig").std_strings;

    pub fn init(allocator: Allocator, data: []const u8) !CffParser {
        var parser = CffParser{
            .data = data,
            .allocator = allocator,
        };
        errdefer parser.deinit();
        try parser.parse();
        return parser;
    }

    pub fn deinit(self: *CffParser) void {
        self.allocator.free(self.charsets);
    }

    fn parse(self: *CffParser) !void {
        var cursor = Cursor{ .data = self.data };

        // 1. Header
        // Card8 major, Card8 minor, Card8 hdrSize, OffSize offSize
        if (cursor.remaining() < 4) return CffError.TruncatedData;
        const major = cursor.readCard8();
        const minor = cursor.readCard8();
        _ = minor;
        const hdr_size = cursor.readCard8();
        const off_size = cursor.readCard8();
        _ = off_size;

        if (major != 1) return CffError.UnsupportedFeature; // Only CFF 1.0 supported

        // Move to end of header (hdr_size might be larger than 4)
        cursor.pos = hdr_size;

        // 2. Name INDEX
        self.name_index = try Index.parse(&cursor);

        // 3. Top DICT INDEX
        self.top_dict_index = try Index.parse(&cursor);

        // 4. String INDEX
        self.string_index = try Index.parse(&cursor);

        // 5. Global Subr INDEX
        self.global_subr_index = try Index.parse(&cursor);

        // 6. Parse Top DICT (we only support the first font in the Set)
        if (self.top_dict_index.count > 0) {
            const top_dict_data = self.top_dict_index.getData(self.data, 0);
            try self.parseTopDict(top_dict_data);
        }

        // 7. Parse Charstrings INDEX
        if (self.charstrings_offset > 0) {
            var cs_cursor = Cursor{ .data = self.data, .pos = self.charstrings_offset };
            self.charstrings_index = try Index.parse(&cs_cursor);
        }

        // 8. Parse Charset
        if (self.charset_offset > 0 and self.charstrings_index.count > 0) {
            try self.parseCharset();
        }
    }

    fn parseTopDict(self: *CffParser, data: []const u8) !void {
        var p = DictParser{ .data = data };
        while (try p.next()) |op| {
            switch (op.operator) {
                // Offsets and sizes are untrusted; negative values are ignored.
                15 => { // Charset
                    if (op.operands.len > 0) self.charset_offset = std.math.cast(usize, op.operands[0]) orelse 0;
                },
                16 => { // Encoding
                    if (op.operands.len > 0) self.encoding_offset = std.math.cast(usize, op.operands[0]) orelse 0;
                },
                17 => { // CharStrings
                    if (op.operands.len > 0) self.charstrings_offset = std.math.cast(usize, op.operands[0]) orelse 0;
                },
                18 => { // Private
                    if (op.operands.len >= 2) {
                        self.private_dict_size = std.math.cast(usize, op.operands[0]) orelse 0;
                        self.private_dict_offset = std.math.cast(usize, op.operands[1]) orelse 0;
                    }
                },
                // We ignore other operators for now
                else => {},
            }
        }
    }

    fn parseCharset(self: *CffParser) !void {
        // Pre-ISO standard CFF charsets
        if (self.charset_offset == 0) { // ISOAdobe: identity mapping GID -> SID for GIDs 0-228
            const n = @min(self.charstrings_index.count, 229);
            self.charsets = try self.allocator.alloc(u16, n);
            for (0..n) |i| self.charsets[i] = @intCast(i);
            return;
        } else if (self.charset_offset == 1) { // Expert
            return;
        } else if (self.charset_offset == 2) { // ExpertSubset
            return;
        }

        var cursor = Cursor{ .data = self.data, .pos = self.charset_offset };
        const format = cursor.readCard8();
        const num_glyphs = self.charstrings_index.count;

        self.charsets = try self.allocator.alloc(u16, num_glyphs);
        self.charsets[0] = 0; // .notdef

        var gid: usize = 1;

        switch (format) {
            0 => { // Format 0
                while (gid < num_glyphs and cursor.remaining() >= 2) {
                    const sid = cursor.readCard16();
                    self.charsets[gid] = sid;
                    gid += 1;
                }
            },
            1 => { // Format 1
                while (gid < num_glyphs and cursor.remaining() >= 3) {
                    const first_sid = cursor.readCard16();
                    const n_left: usize = cursor.readCard8();
                    for (0..(n_left + 1)) |i| {
                        if (gid + i < num_glyphs) {
                            self.charsets[gid + i] = first_sid +% @as(u16, @truncate(i));
                        }
                    }
                    gid += n_left + 1;
                }
            },
            2 => { // Format 2
                while (gid < num_glyphs and cursor.remaining() >= 4) {
                    const first_sid = cursor.readCard16();
                    const n_left: usize = cursor.readCard16();
                    for (0..(n_left + 1)) |i| {
                        if (gid + i < num_glyphs) {
                            self.charsets[gid + i] = first_sid +% @as(u16, @truncate(i));
                        }
                    }
                    gid += n_left + 1;
                }
            },
            else => return CffError.UnsupportedFeature,
        }
    }

    pub fn getGlyphName(self: *const CffParser, gid: u16) ?[]const u8 {
        if (gid >= self.charsets.len) return null;
        const sid = self.charsets[gid];
        return self.getString(sid);
    }

    pub fn getString(self: *const CffParser, sid: u16) ?[]const u8 {
        if (sid < std_strings.len) {
            return std_strings[sid];
        }
        const index = sid - std_strings.len;
        if (index < self.string_index.count) {
            return self.string_index.getData(self.data, index);
        }
        return null;
    }
};

const Cursor = struct {
    data: []const u8,
    pos: usize = 0,

    fn remaining(self: *Cursor) usize {
        if (self.pos >= self.data.len) return 0;
        return self.data.len - self.pos;
    }

    fn readCard8(self: *Cursor) u8 {
        if (self.pos >= self.data.len) return 0;
        const v = self.data[self.pos];
        self.pos += 1;
        return v;
    }

    fn readCard16(self: *Cursor) u16 {
        if (self.pos + 1 >= self.data.len) return 0;
        const v = std.mem.readInt(u16, self.data[self.pos..][0..2], .big);
        self.pos += 2;
        return v;
    }

    fn readOffSize(self: *Cursor, size: u8) usize {
        var v: usize = 0;
        var i: u8 = 0;
        while (i < size) : (i += 1) {
            v = (v << 8) | self.readCard8();
        }
        return v;
    }
};

const Index = struct {
    count: u16,
    off_size: u8,
    offsets_offset: usize,
    data_offset: usize,

    fn parse(cursor: *Cursor) !Index {
        if (cursor.remaining() < 2) return CffError.TruncatedData;
        const count = cursor.readCard16();
        if (count == 0) {
            return Index{
                .count = 0,
                .off_size = 0,
                .offsets_offset = 0,
                .data_offset = 0,
            };
        }

        if (cursor.remaining() < 1) return CffError.TruncatedData;
        const off_size = cursor.readCard8();
        if (off_size < 1 or off_size > 4) return CffError.InvalidIndex;

        const offsets_offset = cursor.pos;
        // Skip offsets array: (count + 1) * off_size. Widen before the
        // arithmetic; count is u16 and off_size u8.
        const offsets_len = (@as(usize, count) + 1) * off_size;
        if (cursor.remaining() < offsets_len) return CffError.TruncatedData;

        // Offsets are relative to the byte preceding the data array, so they
        // are 1-based, and they must not decrease. The last one ends the data,
        // which must lie within the input. getData relies on all three.
        var offsets_cursor = Cursor{ .data = cursor.data, .pos = offsets_offset };
        var last_offset = offsets_cursor.readOffSize(off_size);
        if (last_offset == 0) return CffError.InvalidIndex;
        for (0..count) |_| {
            const offset = offsets_cursor.readOffSize(off_size);
            if (offset < last_offset) return CffError.InvalidIndex;
            last_offset = offset;
        }
        const data_size = last_offset - 1;

        cursor.pos += offsets_len;
        const data_offset = cursor.pos;
        if (data_size > cursor.remaining()) return CffError.TruncatedData;
        cursor.pos += data_size;

        return Index{
            .count = count,
            .off_size = off_size,
            .offsets_offset = offsets_offset,
            .data_offset = data_offset,
        };
    }

    fn getData(self: Index, full_data: []const u8, index: usize) []const u8 {
        if (index >= self.count) return &[_]u8{};

        // Read offset[index]
        var cursor = Cursor{ .data = full_data, .pos = self.offsets_offset + (index * self.off_size) };
        const start = cursor.readOffSize(self.off_size);
        const end = cursor.readOffSize(self.off_size);

        // Offsets are relative to byte preceding data array. So offset 1 means start of data.
        // real_start = data_offset + start - 1; offsets are 1-based, so 0 is malformed.
        if (start == 0 or end == 0) return &[_]u8{};
        const real_start = self.data_offset + start - 1;
        const real_end = self.data_offset + end - 1;

        if (real_start >= full_data.len or real_end > full_data.len or real_start > real_end) {
            return &[_]u8{};
        }

        return full_data[real_start..real_end];
    }
};

const DictParser = struct {
    data: []const u8,
    pos: usize = 0,
    /// Operands of the operator being read; Op.operands points here and
    /// stays valid until the next call to next(). Per parser, so that
    /// concurrent extraction does not share it.
    operand_buf: [48]i32 = undefined,

    const Op = struct {
        operator: u16,
        operands: []const i32,
    };

    fn next(self: *DictParser) !?Op {
        if (self.pos >= self.data.len) return null;

        var op_count: usize = 0;

        while (self.pos < self.data.len) {
            const b0 = self.data[self.pos];
            if (b0 <= 21) {
                // Operator
                self.pos += 1;
                var op: u16 = b0;
                if (b0 == 12) {
                    if (self.pos >= self.data.len) return CffError.TruncatedData;
                    const b1 = self.data[self.pos];
                    self.pos += 1;
                    op = (@as(u16, 12) << 8) | b1;
                }
                return Op{ .operator = op, .operands = self.operand_buf[0..op_count] };
            } else if (b0 >= 28 and b0 != 31) {
                // Operand
                if (op_count >= self.operand_buf.len) return CffError.StackUnderflow; // Actually overflow
                self.operand_buf[op_count] = try self.readNumber();
                op_count += 1;
            } else {
                // Reserved or 31 (which is also number prefix 30?) - 30 is representation for real number
                // standard says:
                // 32-246: int
                // 247-250: +int
                // 251-254: -int
                // 255: reserved
                // 28: shortint
                // 29: longint
                // 30: real
                if (op_count >= self.operand_buf.len) return CffError.StackUnderflow;
                self.operand_buf[op_count] = try self.readNumber();
                op_count += 1;
            }
        }
        return null;
    }

    fn readNumber(self: *DictParser) !i32 {
        if (self.pos >= self.data.len) return 0;
        const b0 = self.data[self.pos];
        self.pos += 1;

        if (b0 == 28) { // shortint
            if (self.pos + 1 >= self.data.len) return CffError.TruncatedData;
            const b1 = self.data[self.pos];
            const b2 = self.data[self.pos + 1];
            self.pos += 2;
            return @as(i16, @bitCast(@as(u16, (@as(u16, b1) << 8) | b2)));
        } else if (b0 == 29) { // longint
            if (self.pos + 3 >= self.data.len) return CffError.TruncatedData;
            const v = std.mem.readInt(i32, self.data[self.pos..][0..4], .big);
            self.pos += 4;
            return v;
        } else if (b0 >= 32 and b0 <= 246) {
            return @as(i32, b0) - 139;
        } else if (b0 >= 247 and b0 <= 250) {
            if (self.pos >= self.data.len) return CffError.TruncatedData;
            const b1 = self.data[self.pos];
            self.pos += 1;
            return (@as(i32, b0) - 247) * 256 + @as(i32, b1) + 108;
        } else if (b0 >= 251 and b0 <= 254) {
            if (self.pos >= self.data.len) return CffError.TruncatedData;
            const b1 = self.data[self.pos];
            self.pos += 1;
            return -(@as(i32, b0) - 251) * 256 - @as(i32, b1) - 108;
        } else if (b0 == 30) {
            // Real number: packed nibbles -> ASCII -> float -> round to i32
            var buf: [32]u8 = undefined;
            var buf_len: usize = 0;
            outer: while (self.pos < self.data.len) {
                const b = self.data[self.pos];
                self.pos += 1;
                inline for (0..2) |half| {
                    const nibble: u8 = if (half == 0) (b >> 4) else (b & 0xF);
                    switch (nibble) {
                        0...9 => {
                            if (buf_len < buf.len) {
                                buf[buf_len] = '0' + nibble;
                                buf_len += 1;
                            }
                        },
                        0xA => {
                            if (buf_len < buf.len) {
                                buf[buf_len] = '.';
                                buf_len += 1;
                            }
                        },
                        0xB => {
                            if (buf_len < buf.len) {
                                buf[buf_len] = 'E';
                                buf_len += 1;
                            }
                        },
                        0xC => {
                            if (buf_len + 2 <= buf.len) {
                                buf[buf_len] = 'E';
                                buf[buf_len + 1] = '-';
                                buf_len += 2;
                            }
                        },
                        0xE => {
                            if (buf_len < buf.len) {
                                buf[buf_len] = '-';
                                buf_len += 1;
                            }
                        },
                        0xF => break :outer,
                        else => {},
                    }
                }
            }
            const f = std.fmt.parseFloat(f64, buf[0..buf_len]) catch 0.0;
            if (std.math.isNan(f) or std.math.isInf(f)) return 0;
            return std.math.lossyCast(i32, @round(f));
        }
        return 0;
    }
};

// ============================================================================
// TESTS
// ============================================================================

test "CFF parser rejects malformed indexes without trapping" {
    // Header (1.0, hdrSize 4) then a Name INDEX with count 65535 and a bad
    // offSize, then one with offSize 1 and a zero last offset.
    const bad_off_size = [_]u8{ 1, 0, 4, 1, 0xFF, 0xFF, 9 };
    if (CffParser.init(std.testing.allocator, &bad_off_size)) |p| {
        var parsed = p;
        parsed.deinit();
        return error.TestExpectedError;
    } else |_| {}
    const zero_offset = [_]u8{ 1, 0, 4, 1, 0, 1, 1, 0, 0 };
    if (CffParser.init(std.testing.allocator, &zero_offset)) |p| {
        var parsed = p;
        parsed.deinit();
        return error.TestExpectedError;
    } else |_| {}
    // Huge count with too little data.
    const huge = [_]u8{ 1, 0, 4, 1, 0xFF, 0xFF, 4, 0, 0, 0, 1 };
    if (CffParser.init(std.testing.allocator, &huge)) |p| {
        var parsed = p;
        parsed.deinit();
        return error.TestExpectedError;
    } else |_| {}
}

test "DictParser clamps out-of-range reals" {
    // 9E20: nibbles 9, B('E'), 2, 0, F
    var p = DictParser{ .data = &[_]u8{ 0x1E, 0x9B, 0x20, 0xFF }, .pos = 0 };
    try std.testing.expectEqual(@as(i32, std.math.maxInt(i32)), try p.readNumber());
}

test "DictParser decodes CFF real number nibbles" {
    // Encode 3.14: nibbles 3, A('.'), 1, 4, F(end)
    // Packed: (3,A)=0x3A, (1,4)=0x14, (F,0)=0xF0
    // b0 = 0x1E (30 decimal) signals real number
    var p = DictParser{ .data = &[_]u8{ 0x1E, 0x3A, 0x14, 0xF0 }, .pos = 0 };
    const n = try p.readNumber();
    try std.testing.expectEqual(@as(i32, 3), n); // round(3.14) = 3
}

test "DictParser decodes negative CFF real number" {
    // Encode -1.5: nibbles E('-'), 1, A('.'), 5, F(end)
    // Packed: (E,1)=0xE1, (A,5)=0xA5, (F,0)=0xF0
    var p = DictParser{ .data = &[_]u8{ 0x1E, 0xE1, 0xA5, 0xF0 }, .pos = 0 };
    const n = try p.readNumber();
    try std.testing.expectEqual(@as(i32, -2), n); // round(-1.5) = -2 (away from zero)
}

test "CFF ISOAdobe charset is identity mapping" {
    // Construct a minimal CffParser state that triggers the ISOAdobe path:
    // charset_offset == 0 with 10 charstrings.
    var parser = CffParser{
        .data = &[_]u8{},
        .allocator = std.testing.allocator,
        .charset_offset = 0,
        .charstrings_index = .{
            .count = 10,
            .off_size = 1,
            .offsets_offset = 0,
            .data_offset = 0,
        },
    };
    try parser.parseCharset();
    defer parser.deinit();

    try std.testing.expectEqual(@as(usize, 10), parser.charsets.len);
    // Identity mapping: charsets[gid] == gid for all populated GIDs
    for (0..10) |i| {
        try std.testing.expectEqual(@as(u16, @intCast(i)), parser.charsets[i]);
    }
    // GID 0 → SID 0 → ".notdef" via standard CFF string table
    try std.testing.expectEqualStrings(".notdef", parser.getGlyphName(0).?);
    // GID 1 → SID 1 → "space"
    try std.testing.expectEqualStrings("space", parser.getGlyphName(1).?);
}

/// Build a CFF with one font: header, Name INDEX "A", a Top DICT INDEX
/// holding `top_dict`, empty String and Global Subr INDEXes, then `tail`.
/// Top DICT offsets into `tail` start at cffTailOffset(top_dict.len).
fn buildTestCff(allocator: Allocator, top_dict: []const u8, tail: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, &.{ 1, 0, 4, 1 }); // header
    try out.appendSlice(allocator, &.{ 0, 1, 1, 1, 2, 'A' }); // Name INDEX
    try out.appendSlice(allocator, &.{ 0, 1, 1, 1, @intCast(top_dict.len + 1) }); // Top DICT INDEX
    try out.appendSlice(allocator, top_dict);
    try out.appendSlice(allocator, &.{ 0, 0, 0, 0 }); // String, Global Subr INDEX
    try out.appendSlice(allocator, tail);
    return out.toOwnedSlice(allocator);
}

fn cffTailOffset(top_dict_len: usize) usize {
    return 4 + 6 + 5 + top_dict_len + 4;
}

test "CFF INDEX with 65535 entries does not overflow the offset size" {
    // Fuzz input (cff.zig:257): (count + 1) * off_size was computed in u16.
    const data = [_]u8{ 1, 0, 4, 1, 0xFF, 0xFF, 0x01 };
    try std.testing.expectError(CffError.TruncatedData, CffParser.init(std.testing.allocator, &data));
}

test "CFF INDEX last-offset position does not overflow" {
    // Fuzz input (cff.zig:263): count * off_size was computed in u16.
    const allocator = std.testing.allocator;
    const count: usize = 0x8000;
    const data = try allocator.alloc(u8, 4 + 3 + (count + 1) * 2 + 1);
    defer allocator.free(data);
    @memset(data, 0);
    @memcpy(data[0..7], &[_]u8{ 1, 0, 4, 1, 0x80, 0x00, 2 });
    // Last offset 0 is invalid (offsets are 1-based).
    try std.testing.expectError(CffError.InvalidIndex, CffParser.init(allocator, data));
    // Off sizes outside 1..4 are invalid.
    data[6] = 9;
    try std.testing.expectError(CffError.InvalidIndex, CffParser.init(allocator, data));
}

test "CFF INDEX rejects zero, decreasing and out-of-range offsets" {
    const allocator = std.testing.allocator;
    // Name INDEX of two entries with 1-byte offsets, then empty Top DICT,
    // String and Global Subr INDEXes.
    const bad_offsets = [_][3]u8{
        .{ 0, 1, 3 }, // first offset 0: getData computed data_offset + 0 - 1
        .{ 1, 4, 3 }, // decreasing
    };
    for (bad_offsets) |offsets| {
        const data = [_]u8{ 1, 0, 4, 1, 0, 2, 1 } ++ offsets ++ [_]u8{ 'A', 'B', 0, 0, 0, 0, 0, 0 };
        try std.testing.expectError(CffError.InvalidIndex, CffParser.init(allocator, &data));
    }

    // A CharStrings INDEX (the last one parsed) whose data runs past the
    // input: offsets 1 and 9, but only two data bytes.
    const top_dict = [_]u8{ 139 + @as(u8, @intCast(cffTailOffset(2))), 17 };
    const data = try buildTestCff(allocator, &top_dict, &.{ 0, 1, 1, 1, 9, 'A', 'B' });
    defer allocator.free(data);
    try std.testing.expectError(CffError.TruncatedData, CffParser.init(allocator, data));
}

test "CFF Top DICT ignores negative offsets" {
    // Fuzz input (cff.zig:105, :116): -1 (byte 138) as charset, CharStrings and
    // Private offsets was @intCast to usize.
    const allocator = std.testing.allocator;
    const data = try buildTestCff(allocator, &.{ 138, 15, 138, 17, 138, 138, 18 }, &.{});
    defer allocator.free(data);
    var parser = try CffParser.init(allocator, data);
    defer parser.deinit();
    try std.testing.expectEqual(@as(usize, 0), parser.charset_offset);
    try std.testing.expectEqual(@as(usize, 0), parser.charstrings_offset);
    try std.testing.expectEqual(@as(usize, 0), parser.private_dict_size);
}

test "CFF real operand beyond i32 saturates" {
    // 1E20: nibbles 1, B('E'), 2, 0, F(end)
    var p = DictParser{ .data = &[_]u8{ 0x1E, 0x1B, 0x20, 0xFF }, .pos = 0 };
    try std.testing.expectEqual(@as(i32, std.math.maxInt(i32)), try p.readNumber());
}

/// CFF with `charset` bytes followed by a CharStrings INDEX of 300 empty glyphs.
fn buildCharsetTestCff(allocator: Allocator, charset: []const u8) ![]u8 {
    // Top DICT: <charset offset> 15 <CharStrings offset> 17, as longints (29).
    const tail_off = cffTailOffset(12);
    var dict: [12]u8 = undefined;
    dict[0] = 29;
    std.mem.writeInt(i32, dict[1..5], @intCast(tail_off), .big);
    dict[5] = 15;
    dict[6] = 29;
    std.mem.writeInt(i32, dict[7..11], @intCast(tail_off + charset.len), .big);
    dict[11] = 17;

    var tail: std.ArrayList(u8) = .empty;
    defer tail.deinit(allocator);
    try tail.appendSlice(allocator, charset);
    const glyphs: u16 = 300;
    try tail.appendSlice(allocator, &.{ @intCast(glyphs >> 8), @truncate(glyphs), 1 });
    try tail.appendNTimes(allocator, 1, glyphs + 1);
    return buildTestCff(allocator, &dict, tail.items);
}

test "CFF charset ranges wrap instead of overflowing" {
    // Format 1: first SID 0xFFFF with n_left 255 overflowed u16 (SID) and u8
    // (n_left + 1). Format 2: n_left 0xFFFF overflowed u16.
    const allocator = std.testing.allocator;

    const f1 = try buildCharsetTestCff(allocator, &.{ 1, 0xFF, 0xFF, 0xFF });
    defer allocator.free(f1);
    var p1 = try CffParser.init(allocator, f1);
    defer p1.deinit();
    try std.testing.expectEqual(@as(usize, 300), p1.charsets.len);
    try std.testing.expectEqual(@as(u16, 0xFFFF), p1.charsets[1]);
    try std.testing.expectEqual(@as(u16, 0), p1.charsets[2]);

    const f2 = try buildCharsetTestCff(allocator, &.{ 2, 0x00, 0x05, 0xFF, 0xFF });
    defer allocator.free(f2);
    var p2 = try CffParser.init(allocator, f2);
    defer p2.deinit();
    try std.testing.expectEqual(@as(u16, 5), p2.charsets[1]);
    try std.testing.expectEqual(@as(u16, 303), p2.charsets[299]);
}

test "CFF unsupported charset format does not leak" {
    const allocator = std.testing.allocator;
    const data = try buildCharsetTestCff(allocator, &.{ 7, 0, 0, 0 });
    defer allocator.free(data);
    try std.testing.expectError(CffError.UnsupportedFeature, CffParser.init(allocator, data));
}

test "CFF Top DICT parsing is safe on concurrent threads" {
    // DictParser kept its operands in one global buffer, so parsers on
    // other threads overwrote them between parsing and use.
    const allocator = std.testing.allocator;
    const thread_count = 4;
    const iterations = 20_000;

    var fonts: [thread_count][]u8 = undefined;
    var built: usize = 0;
    defer for (fonts[0..built]) |font| allocator.free(font);
    for (0..thread_count) |t| {
        // 46 shortint operands of a per-thread value, then Private (18),
        // which reads the first two as size and offset.
        const value: u16 = 1000 + @as(u16, @intCast(t)) * 7;
        var top_dict: [46 * 3 + 1]u8 = undefined;
        for (0..46) |i| top_dict[i * 3 ..][0..3].* = .{ 28, @intCast(value >> 8), @truncate(value) };
        top_dict[46 * 3] = 18;
        fonts[t] = try buildTestCff(allocator, &top_dict, &.{});
        built += 1;
    }

    const Worker = struct {
        fn run(font: []const u8, expected: usize, mismatches: *usize) void {
            for (0..iterations) |_| {
                var parser = CffParser.init(std.testing.allocator, font) catch {
                    mismatches.* += 1;
                    continue;
                };
                defer parser.deinit();
                if (parser.private_dict_size != expected or parser.private_dict_offset != expected) mismatches.* += 1;
            }
        }
    };
    var mismatches: [thread_count]usize = @splat(0);
    {
        // Join every worker started, also when a later spawn fails: they
        // use this test's stack.
        var threads: [thread_count]std.Thread = undefined;
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        while (started < thread_count) : (started += 1) {
            threads[started] = try std.Thread.spawn(.{}, Worker.run, .{ fonts[started], 1000 + started * 7, &mismatches[started] });
        }
    }
    for (mismatches) |m| try std.testing.expectEqual(@as(usize, 0), m);
}
