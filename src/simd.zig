//! SIMD-accelerated utilities for PDF parsing
//!
//! These are the hot paths that can beat MuPDF:
//! 1. Whitespace skipping (content streams are whitespace-heavy)
//! 2. Delimiter detection (finding string/array/dict boundaries)
//! 3. Keyword search (finding "stream", "endstream", "startxref")
//! 4. Number parsing (content streams are full of coordinates)

const std = @import("std");
const builtin = @import("builtin");

// Detect available SIMD
const has_avx2 = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx2);
const has_sse42 = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .sse4_2);
const has_neon = builtin.cpu.arch == .aarch64;

/// Vector type for SIMD operations
const Vec = if (has_avx2)
    @Vector(32, u8)
else if (has_sse42 or has_neon)
    @Vector(16, u8)
else
    @Vector(8, u8); // Fallback

const vec_len = @typeInfo(Vec).vector.len;
const Mask = switch (vec_len) {
    8 => u8,
    16 => u16,
    32 => u32,
    else => @compileError("unsupported SIMD vector length"),
};

// ============================================================================
// WHITESPACE SKIPPING
// ============================================================================

/// PDF whitespace characters: space, tab, LF, CR, FF, NUL
const ws_mask_space: Vec = @splat(' ');
const ws_mask_tab: Vec = @splat('\t');
const ws_mask_lf: Vec = @splat('\n');
const ws_mask_cr: Vec = @splat('\r');
const ws_mask_ff: Vec = @splat(0x0C);
const ws_mask_nul: Vec = @splat(0x00);

/// Skip whitespace using SIMD - returns index of first non-whitespace
pub fn skipWhitespace(data: []const u8, start: usize) usize {
    var i = start;

    // Process in vector-sized chunks
    while (i + vec_len <= data.len) {
        const chunk: Vec = data[i..][0..vec_len].*;

        // Compare against all whitespace characters
        const is_space = chunk == ws_mask_space;
        const is_tab = chunk == ws_mask_tab;
        const is_lf = chunk == ws_mask_lf;
        const is_cr = chunk == ws_mask_cr;
        const is_ff = chunk == ws_mask_ff;
        const is_nul = chunk == ws_mask_nul;

        // Combine results
        const is_ws = @as(@Vector(vec_len, bool), is_space) |
            @as(@Vector(vec_len, bool), is_tab) |
            @as(@Vector(vec_len, bool), is_lf) |
            @as(@Vector(vec_len, bool), is_cr) |
            @as(@Vector(vec_len, bool), is_ff) |
            @as(@Vector(vec_len, bool), is_nul);

        // Find first non-whitespace
        const mask = ~@as(Mask, @bitCast(is_ws));
        if (mask != 0) {
            return i + @ctz(mask);
        }

        i += vec_len;
    }

    // Scalar fallback for remainder
    while (i < data.len) : (i += 1) {
        const c = data[i];
        if (c != ' ' and c != '\t' and c != '\n' and c != '\r' and c != 0x0C and c != 0x00) {
            return i;
        }
    }

    return i;
}

// ============================================================================
// DELIMITER DETECTION
// ============================================================================

/// PDF delimiters
const delimiters = "()<>[]{}/%";

/// Find next delimiter - critical for tokenization
pub fn findDelimiter(data: []const u8, start: usize) ?usize {
    var i = start;

    // SIMD path: check for any delimiter
    while (i + vec_len <= data.len) {
        const chunk: Vec = data[i..][0..vec_len].*;

        var found = @as(@Vector(vec_len, bool), @splat(false));
        inline for (delimiters) |d| {
            const mask: Vec = @splat(d);
            found = found | (chunk == mask);
        }

        // Also check for whitespace as "delimiter" for tokens
        found = found | (chunk == ws_mask_space);
        found = found | (chunk == ws_mask_tab);
        found = found | (chunk == ws_mask_lf);
        found = found | (chunk == ws_mask_cr);

        const mask = @as(Mask, @bitCast(found));
        if (mask != 0) {
            return i + @ctz(mask);
        }

        i += vec_len;
    }

    // Scalar fallback
    while (i < data.len) : (i += 1) {
        const c = data[i];
        if (isDelimiterOrWhitespace(c)) return i;
    }

    return null;
}

fn isDelimiterOrWhitespace(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', '\r', 0x0C, 0x00 => true,
        '(', ')', '<', '>', '[', ']', '{', '}', '/', '%' => true,
        else => false,
    };
}

// ============================================================================
// KEYWORD SEARCH
// ============================================================================

/// Find "stream\r\n" or "stream\n" - critical for stream parsing
pub fn findStreamKeyword(data: []const u8, start: usize) ?usize {
    // "stream" is 6 bytes - we can use SIMD to find 's' then verify
    const s_mask: Vec = @splat('s');

    var i = start;
    while (i + vec_len <= data.len) {
        const chunk: Vec = data[i..][0..vec_len].*;
        const is_s = chunk == s_mask;
        const mask = @as(Mask, @bitCast(is_s));

        if (mask != 0) {
            // Found 's' - check if it's "stream"
            var bit_pos: usize = 0;
            var remaining = mask;
            while (remaining != 0) {
                bit_pos = @ctz(remaining);
                const pos = i + bit_pos;

                if (pos + 6 <= data.len and std.mem.eql(u8, data[pos..][0..6], "stream")) {
                    // Verify followed by whitespace
                    if (pos + 6 < data.len) {
                        const next = data[pos + 6];
                        if (next == '\r' or next == '\n' or next == ' ') {
                            return pos;
                        }
                    }
                }

                remaining &= remaining - 1; // Clear lowest bit
            }
        }

        i += vec_len;
    }

    // Scalar fallback
    return std.mem.indexOf(u8, data[start..], "stream");
}

/// Find "endstream" - needed to know stream length
pub fn findEndstreamKeyword(data: []const u8, start: usize) ?usize {
    const e_mask: Vec = @splat('e');

    var i = start;
    while (i + vec_len <= data.len) {
        const chunk: Vec = data[i..][0..vec_len].*;
        const is_e = chunk == e_mask;
        const mask = @as(Mask, @bitCast(is_e));

        if (mask != 0) {
            var bit_pos: usize = 0;
            var remaining = mask;
            while (remaining != 0) {
                bit_pos = @ctz(remaining);
                const pos = i + bit_pos;

                if (pos + 9 <= data.len and std.mem.eql(u8, data[pos..][0..9], "endstream")) {
                    return pos;
                }

                remaining &= remaining - 1;
            }
        }

        i += vec_len;
    }

    return std.mem.indexOf(u8, data[start..], "endstream");
}

/// Find "startxref" from end of file
pub fn findStartxref(data: []const u8) ?usize {
    // Search backwards - startxref should be near EOF
    const search_len = @min(data.len, 1024);
    const search_start = data.len - search_len;

    return if (std.mem.indexOf(u8, data[search_start..], "startxref")) |pos|
        search_start + pos
    else
        null;
}

// ============================================================================
// NUMBER PARSING
// ============================================================================

/// value * 10 + digit, or null when that leaves the i64 range.
fn appendDigit(value: i64, digit_char: u8) ?i64 {
    const shifted = @mulWithOverflow(value, 10);
    if (shifted[1] != 0) return null;
    const sum = @addWithOverflow(shifted[0], @as(i64, digit_char - '0'));
    if (sum[1] != 0) return null;
    return sum[0];
}

/// Fast integer parsing - content streams are full of numbers
pub fn parseInt(data: []const u8) ?struct { value: i64, consumed: usize } {
    if (data.len == 0) return null;

    var i: usize = 0;
    var negative = false;

    // Handle sign
    if (data[0] == '-') {
        negative = true;
        i = 1;
    } else if (data[0] == '+') {
        i = 1;
    }

    if (i >= data.len or data[i] < '0' or data[i] > '9') return null;

    var value: i64 = 0;
    var overflow = false;

    // Saturate on long digit runs; the input is untrusted. Overflow
    // saturates to the bound of the number's sign, so -9223372036854775808
    // and below give minInt(i64).
    while (i < data.len and data[i] >= '0' and data[i] <= '9') : (i += 1) {
        if (!overflow) {
            if (appendDigit(value, data[i])) |next| value = next else overflow = true;
        }
    }

    const result: i64 = if (overflow)
        (if (negative) std.math.minInt(i64) else std.math.maxInt(i64))
    else if (negative) -value else value;
    return .{ .value = result, .consumed = i };
}

pub const ParsedFloat = struct { value: f64, consumed: usize };

/// Exact powers of ten. Every 10^k for k <= 22 is representable in f64,
/// and equals std.math.pow(f64, 10, k) (checked in the tests below).
const pow10 = [_]f64{
    1e0,  1e1,  1e2,  1e3,  1e4,  1e5,  1e6,  1e7,  1e8,  1e9,  1e10, 1e11,
    1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
};

/// Digits that always fit in an i64 accumulator (10^18 < 2^63).
const max_fast_digits = 18;

/// Fast float parsing
pub fn parseFloat(data: []const u8) ?ParsedFloat {
    if (data.len == 0) return null;

    var i: usize = 0;
    var negative = false;

    // Handle sign
    if (data[0] == '-') {
        negative = true;
        i = 1;
    } else if (data[0] == '+') {
        i = 1;
    }

    var int_part: i64 = 0;
    var frac_part: i64 = 0;
    var frac_digits: u32 = 0;
    var has_int = false;
    var has_frac = false;

    // Integer part. A run longer than max_fast_digits could overflow i64;
    // such numbers (rare, and untrusted) go to parseFloatLong.
    const int_start = i;
    while (i < data.len and data[i] >= '0' and data[i] <= '9') : (i += 1) {
        if (i - int_start == max_fast_digits) return parseFloatLong(data);
        int_part = int_part * 10 + (data[i] - '0');
        has_int = true;
    }

    // Decimal point
    if (i < data.len and data[i] == '.') {
        i += 1;

        // Fractional part. Digits past 18 are below f64 precision; skip them.
        while (i < data.len and data[i] >= '0' and data[i] <= '9') : (i += 1) {
            if (frac_digits == max_fast_digits) return parseFloatLong(data);
            frac_part = frac_part * 10 + (data[i] - '0');
            frac_digits += 1;
            has_frac = true;
        }
    }

    if (!has_int and !has_frac) return null;

    var value: f64 = @floatFromInt(int_part);
    if (frac_digits > 0) {
        // frac_digits <= max_fast_digits here, inside the table.
        value += @as(f64, @floatFromInt(frac_part)) / pow10[frac_digits];
    }

    return .{
        .value = if (negative) -value else value,
        .consumed = i,
    };
}

/// parseFloat for numbers with more than max_fast_digits integer or
/// fractional digits. Same result as parseFloat where both apply.
noinline fn parseFloatLong(data: []const u8) ?ParsedFloat {
    var i: usize = 0;
    var negative = false;
    if (data[0] == '-') {
        negative = true;
        i = 1;
    } else if (data[0] == '+') {
        i = 1;
    }

    var int_part: i64 = 0;
    // Integer digits past i64 range continue in floating point.
    var int_big: ?f64 = null;
    var frac_part: i64 = 0;
    var frac_digits: u32 = 0;
    var frac_full = false;
    var has_int = false;
    var has_frac = false;

    while (i < data.len and data[i] >= '0' and data[i] <= '9') : (i += 1) {
        const digit: f64 = @floatFromInt(data[i] - '0');
        if (int_big) |big| {
            int_big = big * 10 + digit;
        } else if (appendDigit(int_part, data[i])) |next| {
            int_part = next;
        } else {
            int_big = @as(f64, @floatFromInt(int_part)) * 10 + digit;
        }
        has_int = true;
    }

    if (i < data.len and data[i] == '.') {
        i += 1;

        // Fractional digits that no longer fit in i64 are below f64
        // precision and are consumed but dropped.
        while (i < data.len and data[i] >= '0' and data[i] <= '9') : (i += 1) {
            if (!frac_full) {
                if (appendDigit(frac_part, data[i])) |next| {
                    frac_part = next;
                    frac_digits += 1;
                } else {
                    frac_full = true;
                }
            }
            has_frac = true;
        }
    }

    if (!has_int and !has_frac) return null;

    var value: f64 = int_big orelse @floatFromInt(int_part);
    if (frac_digits > 0) {
        // Leading zeros keep frac_part small, so frac_digits can pass the
        // table (0.000...0001); fall back to pow there.
        const divisor = if (frac_digits < pow10.len)
            pow10[frac_digits]
        else
            std.math.pow(f64, 10.0, @floatFromInt(frac_digits));
        value += @as(f64, @floatFromInt(frac_part)) / divisor;
    }

    return .{
        .value = if (negative) -value else value,
        .consumed = i,
    };
}

// ============================================================================
// STRING SCANNING
// ============================================================================

/// Find matching parenthesis for PDF string literals
/// PDF strings can be nested: (hello (world))
pub fn findStringEnd(data: []const u8, start: usize) ?usize {
    var depth: usize = 1;
    var i = start;

    // Use SIMD to find ( ) \ characters quickly
    const open_mask: Vec = @splat('(');
    const close_mask: Vec = @splat(')');
    const escape_mask: Vec = @splat('\\');

    while (i + vec_len <= data.len and depth > 0) {
        const chunk: Vec = data[i..][0..vec_len].*;

        const is_open = chunk == open_mask;
        const is_close = chunk == close_mask;
        const is_escape = chunk == escape_mask;

        const interesting = @as(@Vector(vec_len, bool), is_open) |
            @as(@Vector(vec_len, bool), is_close) |
            @as(@Vector(vec_len, bool), is_escape);

        const mask = @as(Mask, @bitCast(interesting));

        if (mask == 0) {
            // No interesting characters - skip entire chunk
            i += vec_len;
            continue;
        }

        // Process byte-by-byte within this chunk
        var j: usize = 0;
        while (j < vec_len and depth > 0) : (j += 1) {
            const c = data[i + j];
            if (c == '\\') {
                j += 1; // Skip escaped character
            } else if (c == '(') {
                depth += 1;
            } else if (c == ')') {
                depth -= 1;
            }
        }
        i += j;

        if (depth == 0) return i;
    }

    // Scalar fallback
    while (i < data.len and depth > 0) : (i += 1) {
        const c = data[i];
        if (c == '\\' and i + 1 < data.len) {
            i += 1;
        } else if (c == '(') {
            depth += 1;
        } else if (c == ')') {
            depth -= 1;
        }
    }

    return if (depth == 0) i else null;
}

/// Find '>' for hex strings
pub fn findHexStringEnd(data: []const u8, start: usize) ?usize {
    const close_mask: Vec = @splat('>');

    var i = start;
    while (i + vec_len <= data.len) {
        const chunk: Vec = data[i..][0..vec_len].*;
        const is_close = chunk == close_mask;
        const mask = @as(Mask, @bitCast(is_close));

        if (mask != 0) {
            return i + @ctz(mask);
        }

        i += vec_len;
    }

    // Scalar fallback
    while (i < data.len) : (i += 1) {
        if (data[i] == '>') return i;
    }

    return null;
}

// ============================================================================
// SUBSTRING SEARCH
// ============================================================================

/// Find a substring in data. Used for finding keywords like "startxref", "stream", etc.
pub fn findSubstring(data: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > data.len) return null;

    const first_byte = needle[0];
    const first_mask: Vec = @splat(first_byte);

    var i: usize = 0;

    // SIMD path: find potential matches using first byte
    while (i + vec_len <= data.len) {
        const chunk: Vec = data[i..][0..vec_len].*;
        const matches = chunk == first_mask;
        var mask = @as(Mask, @bitCast(matches));

        while (mask != 0) {
            const offset = @ctz(mask);
            const pos = i + offset;

            // Verify full needle match
            if (pos + needle.len <= data.len) {
                if (std.mem.eql(u8, data[pos..][0..needle.len], needle)) {
                    return pos;
                }
            }

            // Clear this bit and continue
            mask &= mask - 1;
        }

        i += vec_len;
    }

    // Scalar fallback for remainder
    while (i + needle.len <= data.len) : (i += 1) {
        if (data[i] == first_byte) {
            if (std.mem.eql(u8, data[i..][0..needle.len], needle)) {
                return i;
            }
        }
    }

    return null;
}

/// Find all occurrences of a substring (returns iterator)
pub fn findAllSubstrings(data: []const u8, needle: []const u8) SubstringIterator {
    return .{ .data = data, .needle = needle, .pos = 0 };
}

pub const SubstringIterator = struct {
    data: []const u8,
    needle: []const u8,
    pos: usize,

    pub fn next(self: *SubstringIterator) ?usize {
        if (self.pos >= self.data.len) return null;

        const result = findSubstring(self.data[self.pos..], self.needle);
        if (result) |offset| {
            const absolute_pos = self.pos + offset;
            self.pos = absolute_pos + 1;
            return absolute_pos;
        }
        return null;
    }
};

// ============================================================================
// TESTS
// ============================================================================

test "skipWhitespace" {
    const data = "   \t\n\r  hello";
    const result = skipWhitespace(data, 0);
    try std.testing.expectEqual(@as(usize, 8), result);
    try std.testing.expectEqual(@as(u8, 'h'), data[result]);
}

test "SIMD masks cover vector boundaries and scalar remainder" {
    var data: [2 * vec_len + 1]u8 = @splat(' ');
    try std.testing.expectEqual(data.len, skipWhitespace(&data, 0));
    try std.testing.expectEqual(@as(?usize, null), findHexStringEnd(&data, 0));
    try std.testing.expectEqual(@as(?usize, null), findSubstring(&data, ">"));

    for ([_]usize{ 0, vec_len - 1, vec_len, data.len - 1 }) |pos| {
        data[pos] = '>';
        try std.testing.expectEqual(pos, skipWhitespace(&data, 0));
        try std.testing.expectEqual(@as(?usize, pos), findHexStringEnd(&data, 0));
        try std.testing.expectEqual(@as(?usize, pos), findSubstring(&data, ">"));
        data[pos] = ' ';
    }
}

test "skipWhitespace no whitespace" {
    const data = "hello";
    const result = skipWhitespace(data, 0);
    try std.testing.expectEqual(@as(usize, 0), result);
}

test "findDelimiter" {
    const data = "hello world/name";
    const result = findDelimiter(data, 0);
    try std.testing.expectEqual(@as(usize, 5), result.?); // space after "hello"
}

test "parseInt" {
    const result1 = parseInt("12345abc");
    try std.testing.expectEqual(@as(i64, 12345), result1.?.value);
    try std.testing.expectEqual(@as(usize, 5), result1.?.consumed);

    const result2 = parseInt("-999");
    try std.testing.expectEqual(@as(i64, -999), result2.?.value);
}

test "parseFloat" {
    const result1 = parseFloat("3.14159");
    try std.testing.expectApproxEqRel(@as(f64, 3.14159), result1.?.value, 0.00001);

    const result2 = parseFloat("-0.5");
    try std.testing.expectApproxEqRel(@as(f64, -0.5), result2.?.value, 0.00001);

    const result3 = parseFloat(".25");
    try std.testing.expectApproxEqRel(@as(f64, 0.25), result3.?.value, 0.00001);
}

test "parseInt saturates on long digit runs" {
    const r = parseInt("99999999999999999999999").?;
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), r.value);
    try std.testing.expectEqual(@as(usize, 23), r.consumed);
}

test "parseInt saturates negative numbers to minInt(i64)" {
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), parseInt("-9223372036854775808").?.value);
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), parseInt("-99999999999999999999999").?.value);
    try std.testing.expectEqual(@as(i64, -std.math.maxInt(i64)), parseInt("-9223372036854775807").?.value);
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), parseInt("9223372036854775808").?.value);
}

test "parseFloat keeps the sign of numbers past the i64 range" {
    // Long integer parts continue in floating point; the sign is applied
    // to the magnitude, so both signs give the same absolute value.
    for ([_][]const u8{ "9223372036854775808", "99999999999999999999999", "123456789012345678901234567890.5" }) |digits| {
        var buf: [64]u8 = undefined;
        const neg = try std.fmt.bufPrint(&buf, "-{s}", .{digits});
        const p = parseFloat(digits).?.value;
        const n = parseFloat(neg).?.value;
        try std.testing.expect(p > 0);
        try std.testing.expectEqual(-p, n);
    }
}

test "parseFloat accepts digit runs past i64 range" {
    // Fuzz input: long integer and fractional runs overflowed the i64 accumulators.
    const long_int = "1000000000000000000000000000000";
    const a = parseFloat(long_int).?;
    try std.testing.expectEqual(long_int.len, a.consumed);
    try std.testing.expectApproxEqRel(@as(f64, 1e30), a.value, 1e-12);

    const long_frac = "0.9999999999999999999999999999999999999999 ";
    const b = parseFloat(long_frac).?;
    try std.testing.expectEqual(long_frac.len - 1, b.consumed);
    try std.testing.expectApproxEqRel(@as(f64, 1.0), b.value, 1e-12);

    const c = parseFloat("-9999999999999999999999999.5555555555555555555555555").?;
    try std.testing.expectApproxEqRel(@as(f64, -1e25), c.value, 1e-12);
}

test "parseFloat keeps 19-digit fractions that fit in i64" {
    const r = parseFloat("0.1234567890123456789").?;
    const expected = @as(f64, @floatFromInt(@as(i64, 1234567890123456789))) / std.math.pow(f64, 10.0, 19.0);
    try std.testing.expectEqual(expected, r.value);
}

test "pow10 table matches std.math.pow exactly" {
    for (pow10, 0..) |p, k| {
        const expected = std.math.pow(f64, 10.0, @floatFromInt(k));
        try std.testing.expectEqual(@as(u64, @bitCast(expected)), @as(u64, @bitCast(p)));
    }
}

/// parseFloat before the power-of-ten table: std.math.pow per number and
/// checked accumulation on every digit. Reference for the test below.
fn parseFloatReference(data: []const u8) ?struct { value: f64, consumed: usize } {
    if (data.len == 0) return null;
    var i: usize = 0;
    var negative = false;
    if (data[0] == '-') {
        negative = true;
        i = 1;
    } else if (data[0] == '+') {
        i = 1;
    }
    var int_part: i64 = 0;
    var int_big: ?f64 = null;
    var frac_part: i64 = 0;
    var frac_digits: u32 = 0;
    var frac_full = false;
    var has_int = false;
    var has_frac = false;
    while (i < data.len and data[i] >= '0' and data[i] <= '9') : (i += 1) {
        const digit: f64 = @floatFromInt(data[i] - '0');
        if (int_big) |big| {
            int_big = big * 10 + digit;
        } else if (appendDigit(int_part, data[i])) |next| {
            int_part = next;
        } else {
            int_big = @as(f64, @floatFromInt(int_part)) * 10 + digit;
        }
        has_int = true;
    }
    if (i < data.len and data[i] == '.') {
        i += 1;
        while (i < data.len and data[i] >= '0' and data[i] <= '9') : (i += 1) {
            if (!frac_full) {
                if (appendDigit(frac_part, data[i])) |next| {
                    frac_part = next;
                    frac_digits += 1;
                } else {
                    frac_full = true;
                }
            }
            has_frac = true;
        }
    }
    if (!has_int and !has_frac) return null;
    var value: f64 = int_big orelse @floatFromInt(int_part);
    if (frac_digits > 0) {
        const divisor = std.math.pow(f64, 10.0, @floatFromInt(frac_digits));
        value += @as(f64, @floatFromInt(frac_part)) / divisor;
    }
    return .{ .value = if (negative) -value else value, .consumed = i };
}

fn expectSameAsReference(input: []const u8) !void {
    const want = parseFloatReference(input);
    const got = parseFloat(input);
    try std.testing.expectEqual(want == null, got == null);
    if (want) |w| {
        try std.testing.expectEqual(w.consumed, got.?.consumed);
        try std.testing.expectEqual(@as(u64, @bitCast(w.value)), @as(u64, @bitCast(got.?.value)));
    }
}

test "parseFloat is bit-identical to the pow-based reference" {
    const fixed = [_][]const u8{
        "",                     "-",                    "+",                     ".",
        "-.",                   "0",                    "-0",                    "0.",
        ".0",                   "1.5",                  "-0.25",                 "+3.",
        "612",                  "0.1",                  "0.3",                   "123.456",
        "0.000001",             "99999.99999",          "1.7976931348623157",    "0.1234567890123456789",
        "922337203685477580.7", "9223372036854775807",  "9223372036854775808",   "123456789012345678",
        "1234567890123456789",  "0.999999999999999999", "0.9223372036854775807", "0.9223372036854775808",
        "1e5",                  "12abc",                "3.14.15",               "--1",
    };
    for (fixed) |input| try expectSameAsReference(input);

    // Fractions whose leading zeros run past the power-of-ten table
    // (fuzz input: index out of bounds in parseFloatLong).
    var zeros: [400]u8 = undefined;
    @memset(&zeros, '0');
    for ([_]usize{ 22, 23, 24, 30, 330, 400 }) |n| {
        var buf: [512]u8 = undefined;
        try expectSameAsReference(try std.fmt.bufPrint(&buf, "0.{s}1 ", .{zeros[0..n]}));
        try expectSameAsReference(try std.fmt.bufPrint(&buf, "-12345678901234567890.{s}7", .{zeros[0..n]}));
        try expectSameAsReference(try std.fmt.bufPrint(&buf, ".{s}", .{zeros[0..n]}));
    }

    // Random numbers shaped like content-stream operands: sign, 0-24 integer
    // digits, optional point, 0-24 fractional digits, then a delimiter.
    var prng = std.Random.DefaultPrng.init(0x7a706466);
    const random = prng.random();
    var buf: [64]u8 = undefined;
    for (0..200_000) |_| {
        var n: usize = 0;
        switch (random.uintLessThan(u8, 3)) {
            0 => {},
            1 => {
                buf[n] = '-';
                n += 1;
            },
            else => {
                buf[n] = '+';
                n += 1;
            },
        }
        const int_len = if (random.boolean()) random.uintLessThan(usize, 4) else random.uintLessThan(usize, 25);
        for (0..int_len) |_| {
            buf[n] = '0' + random.uintLessThan(u8, 10);
            n += 1;
        }
        if (random.uintLessThan(u8, 4) != 0) {
            buf[n] = '.';
            n += 1;
            const frac_len = if (random.boolean()) random.uintLessThan(usize, 7) else random.uintLessThan(usize, 25);
            for (0..frac_len) |_| {
                buf[n] = '0' + random.uintLessThan(u8, 10);
                n += 1;
            }
        }
        buf[n] = ' ';
        n += 1;
        try expectSameAsReference(buf[0..n]);
    }
}

test "findStringEnd" {
    const data = "hello (nested) world)extra";
    const result = findStringEnd(data, 0);
    try std.testing.expectEqual(@as(usize, 21), result.?);
}

test "findHexStringEnd" {
    const data = "48656C6C6F>rest";
    const result = findHexStringEnd(data, 0);
    try std.testing.expectEqual(@as(usize, 10), result.?);
}

test "findSubstring" {
    const data = "hello world startxref 12345";
    const result = findSubstring(data, "startxref");
    try std.testing.expectEqual(@as(usize, 12), result.?);
}

test "findSubstring not found" {
    const data = "hello world";
    const result = findSubstring(data, "missing");
    try std.testing.expect(result == null);
}

test "findSubstring at start" {
    const data = "startxref 12345";
    const result = findSubstring(data, "startxref");
    try std.testing.expectEqual(@as(usize, 0), result.?);
}

test "findAllSubstrings" {
    const data = "one stream two stream three stream";
    var iter = findAllSubstrings(data, "stream");

    try std.testing.expectEqual(@as(usize, 4), iter.next().?);
    try std.testing.expectEqual(@as(usize, 15), iter.next().?);
    try std.testing.expectEqual(@as(usize, 28), iter.next().?);
    try std.testing.expect(iter.next() == null);
}

test "parseFloat saturates long digit runs without overflow" {
    const long_frac = "0.12345678901234567890123456789";
    const r = parseFloat(long_frac).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.123456789012345678), r.value, 1e-15);
    try std.testing.expectEqual(long_frac.len, r.consumed);
    const long_int = "123456789012345678901234567890";
    const n = parseFloat(long_int).?;
    try std.testing.expectApproxEqRel(@as(f64, 1.2345678901234568e29), n.value, 1e-12);
}
