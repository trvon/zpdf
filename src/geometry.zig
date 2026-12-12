//! Text geometry: glyph boxes in PDF user space, merged into words.
//!
//! The interpreter in root.zig (`extractWords`) tracks the graphics and
//! text state and calls `WordCollector.addGlyph` for each shown glyph with
//! the glyph's box already transformed to user space. This file holds the
//! matrix math and the word merging so they can be tested on their own.

const std = @import("std");

/// PDF matrix [a b c d e f]; points are row vectors: [x y 1] x M.
pub const Matrix = [6]f64;

pub const identity: Matrix = .{ 1, 0, 0, 1, 0, 0 };

/// a x b (apply a first, then b).
pub fn mul(a: Matrix, b: Matrix) Matrix {
    return .{
        a[0] * b[0] + a[1] * b[2],
        a[0] * b[1] + a[1] * b[3],
        a[2] * b[0] + a[3] * b[2],
        a[2] * b[1] + a[3] * b[3],
        a[4] * b[0] + a[5] * b[2] + b[4],
        a[4] * b[1] + a[5] * b[3] + b[5],
    };
}

pub fn apply(m: Matrix, x: f64, y: f64) [2]f64 {
    return .{ x * m[0] + y * m[2] + m[4], x * m[1] + y * m[3] + m[5] };
}

pub fn translate(tx: f64, ty: f64) Matrix {
    return .{ 1, 0, 0, 1, tx, ty };
}

/// Axis-aligned box of the rectangle [x0,x1] x [y0,y1] under m.
pub fn boxOf(m: Matrix, x0: f64, y0: f64, x1: f64, y1: f64) [4]f64 {
    const corners = [_][2]f64{ apply(m, x0, y0), apply(m, x1, y0), apply(m, x0, y1), apply(m, x1, y1) };
    var out: [4]f64 = .{ corners[0][0], corners[0][1], corners[0][0], corners[0][1] };
    for (corners[1..]) |p| {
        out[0] = @min(out[0], p[0]);
        out[1] = @min(out[1], p[1]);
        out[2] = @max(out[2], p[0]);
        out[3] = @max(out[3], p[1]);
    }
    return out;
}

/// A word: text and its box in user space (y up).
pub const Word = struct {
    x0: f64,
    y0: f64,
    x1: f64,
    y1: f64,
    text: []const u8,
    /// Effective font size in user space (em height).
    font_size: f64,
};

/// One glyph handed to the collector.
pub const GlyphBox = struct {
    /// Box in user space.
    box: [4]f64,
    /// Baseline start and end points in user space.
    start: [2]f64,
    end: [2]f64,
    /// Em size in user space.
    em: f64,
    /// UTF-8 text; empty for unmapped glyphs.
    text: []const u8,
};

/// Merges glyphs into words. A word ends at whitespace or when the next
/// glyph does not continue from the previous one (gap or new line).
pub const WordCollector = struct {
    allocator: std.mem.Allocator,
    words: std.ArrayList(Word) = .empty,
    text: std.ArrayList(u8) = .empty,
    box: [4]f64 = undefined,
    has_word: bool = false,
    last_end: [2]f64 = .{ 0, 0 },
    em: f64 = 0,
    /// Upper bound on words per page (defends against hostile content).
    max_words: usize = 200_000,

    pub fn init(allocator: std.mem.Allocator) WordCollector {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *WordCollector) void {
        for (self.words.items) |w| self.allocator.free(w.text);
        self.words.deinit(self.allocator);
        self.text.deinit(self.allocator);
    }

    fn isWhitespace(text: []const u8) bool {
        if (text.len == 0) return false;
        const view = std.unicode.Utf8View.init(text) catch return false;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| switch (cp) {
            ' ', '\t', '\n', '\r', 0x0c, 0xa0, 0x2000...0x200b, 0x202f, 0x205f, 0x3000 => {},
            else => return false,
        };
        return true;
    }

    /// Ends the current word, if any.
    pub fn flush(self: *WordCollector) !void {
        if (!self.has_word) return;
        self.has_word = false;
        if (self.text.items.len == 0) return;
        if (self.words.items.len >= self.max_words) {
            self.text.clearRetainingCapacity();
            return;
        }
        const owned = try self.allocator.dupe(u8, self.text.items);
        errdefer self.allocator.free(owned);
        try self.words.append(self.allocator, .{
            .x0 = self.box[0],
            .y0 = self.box[1],
            .x1 = self.box[2],
            .y1 = self.box[3],
            .text = owned,
            .font_size = self.em,
        });
        self.text.clearRetainingCapacity();
    }

    pub fn addGlyph(self: *WordCollector, g: GlyphBox) !void {
        if (isWhitespace(g.text)) {
            try self.flush();
            return;
        }
        if (self.has_word) {
            const dx = g.start[0] - self.last_end[0];
            const dy = g.start[1] - self.last_end[1];
            const em = @max(self.em, g.em);
            // Continue the word only when this glyph starts where the last
            // one ended (kerning allowed, gaps and line changes are not).
            const limit = 0.25 * em;
            if (dx * dx + dy * dy > limit * limit) try self.flush();
        }
        if (g.text.len == 0) {
            // Unmapped glyph: it still occupies space in the word.
            if (!self.has_word) return;
        }
        if (!self.has_word) {
            self.has_word = true;
            self.box = g.box;
            self.em = g.em;
        } else {
            self.box[0] = @min(self.box[0], g.box[0]);
            self.box[1] = @min(self.box[1], g.box[1]);
            self.box[2] = @max(self.box[2], g.box[2]);
            self.box[3] = @max(self.box[3], g.box[3]);
            self.em = @max(self.em, g.em);
        }
        try self.text.appendSlice(self.allocator, g.text);
        self.last_end = g.end;
    }

    /// Hands the words to the caller (who frees each text and the slice).
    pub fn toOwnedSlice(self: *WordCollector) ![]Word {
        try self.flush();
        return self.words.toOwnedSlice(self.allocator);
    }
};

pub fn freeWords(allocator: std.mem.Allocator, words: []Word) void {
    for (words) |w| allocator.free(w.text);
    allocator.free(words);
}

test "matrix multiply applies a then b" {
    const scale = Matrix{ 2, 0, 0, 2, 0, 0 };
    const move = translate(10, 5);
    const m = mul(scale, move);
    const p = apply(m, 1, 1);
    try std.testing.expectApproxEqAbs(@as(f64, 12), p[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 7), p[1], 1e-9);
}

test "box of a rotated rectangle" {
    // 90 degrees counter-clockwise.
    const rot = Matrix{ 0, 1, -1, 0, 0, 0 };
    const b = boxOf(rot, 0, 0, 10, 2);
    try std.testing.expectApproxEqAbs(@as(f64, -2), b[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0), b[1], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0), b[2], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 10), b[3], 1e-9);
}

test "words split on spaces and gaps, merge kerned glyphs" {
    var c = WordCollector.init(std.testing.allocator);
    defer c.deinit();
    const em: f64 = 10;
    // "ab" kerned together, then a space, then "c" after a gap of 2 em.
    try c.addGlyph(.{ .box = .{ 0, -2, 5, 8 }, .start = .{ 0, 0 }, .end = .{ 5, 0 }, .em = em, .text = "a" });
    try c.addGlyph(.{ .box = .{ 4.8, -2, 10, 8 }, .start = .{ 4.8, 0 }, .end = .{ 10, 0 }, .em = em, .text = "b" });
    try c.addGlyph(.{ .box = .{ 10, -2, 12, 8 }, .start = .{ 10, 0 }, .end = .{ 12, 0 }, .em = em, .text = " " });
    try c.addGlyph(.{ .box = .{ 40, -2, 45, 8 }, .start = .{ 40, 0 }, .end = .{ 45, 0 }, .em = em, .text = "c" });
    // "d" right after "c" but on the next line.
    try c.addGlyph(.{ .box = .{ 45, -16, 50, -6 }, .start = .{ 45, -14 }, .end = .{ 50, -14 }, .em = em, .text = "d" });
    const words = try c.toOwnedSlice();
    defer freeWords(std.testing.allocator, words);
    try std.testing.expectEqual(@as(usize, 3), words.len);
    try std.testing.expectEqualStrings("ab", words[0].text);
    try std.testing.expectApproxEqAbs(@as(f64, 10), words[0].x1, 1e-9);
    try std.testing.expectEqualStrings("c", words[1].text);
    try std.testing.expectEqualStrings("d", words[2].text);
}

test "no-break space ends a word" {
    var c = WordCollector.init(std.testing.allocator);
    defer c.deinit();
    try c.addGlyph(.{ .box = .{ 0, 0, 5, 10 }, .start = .{ 0, 0 }, .end = .{ 5, 0 }, .em = 10, .text = "a" });
    try c.addGlyph(.{ .box = .{ 5, 0, 7, 10 }, .start = .{ 5, 0 }, .end = .{ 7, 0 }, .em = 10, .text = "\u{a0}" });
    try c.addGlyph(.{ .box = .{ 7, 0, 12, 10 }, .start = .{ 7, 0 }, .end = .{ 12, 0 }, .em = 10, .text = "b" });
    const words = try c.toOwnedSlice();
    defer freeWords(std.testing.allocator, words);
    try std.testing.expectEqual(@as(usize, 2), words.len);
}
