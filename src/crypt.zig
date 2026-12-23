//! Standard security handler: opens encrypted PDFs that need no password.
//!
//! ISO 32000-1 section 7.6 (RC4 and AES-128) and ISO 32000-2 section 7.6
//! (AES-256). Only the empty user password is tried, which is what a reader
//! does before it asks for one.

const std = @import("std");
const parser = @import("parser.zig");

const Object = parser.Object;
const Aes128 = std.crypto.core.aes.Aes128;
const Aes256 = std.crypto.core.aes.Aes256;
const Md5 = std.crypto.hash.Md5;
const sha2 = std.crypto.hash.sha2;

pub const CryptError = error{ UnsupportedEncryption, PasswordRequired, OutOfMemory };

pub const Method = enum { identity, rc4, aes128, aes256 };

/// Stands in for a password shorter than 32 bytes (ISO 32000-1, algorithm 2).
const padding = [32]u8{
    0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41, 0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08,
    0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80, 0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A,
};

pub const Decryptor = struct {
    key: [32]u8,
    key_len: usize,
    streams: Method,
    strings: Method,

    /// `dict` is the encryption dictionary and `id` the first string of the
    /// trailer's /ID, empty if there is none.
    pub fn init(dict: Object.Dict, id: []const u8) CryptError!Decryptor {
        const filter = dict.getName("Filter") orelse return error.UnsupportedEncryption;
        if (!std.mem.eql(u8, filter, "Standard")) return error.UnsupportedEncryption;
        const version = dict.getInt("V") orelse 0;
        const revision = dict.getInt("R") orelse 0;

        var self = Decryptor{ .key = undefined, .key_len = 0, .streams = .rc4, .strings = .rc4 };
        switch (version) {
            1 => self.key_len = 5,
            2 => {
                const bits = dict.getInt("Length") orelse 40;
                if (bits < 40 or bits > 128 or @mod(bits, 8) != 0) return error.UnsupportedEncryption;
                self.key_len = @intCast(@divExact(bits, 8));
            },
            4, 5 => {
                // /Length is not reliable here: writers give it in bits or bytes.
                self.key_len = if (version == 4) 16 else 32;
                self.streams = try cryptFilter(dict, "StmF", version);
                self.strings = try cryptFilter(dict, "StrF", version);
            },
            else => return error.UnsupportedEncryption,
        }

        const user = dict.getString("U") orelse return error.UnsupportedEncryption;
        if (version == 5) {
            if (revision != 5 and revision != 6) return error.UnsupportedEncryption;
            try self.openAes256(dict, user, revision);
        } else {
            if (revision < 2 or revision > 4) return error.UnsupportedEncryption;
            try self.openMd5(dict, user, id, revision);
        }
        return self;
    }

    /// Algorithms 2, 4 and 5: make the key, then check it against /U.
    fn openMd5(self: *Decryptor, dict: Object.Dict, user: []const u8, id: []const u8, revision: i64) CryptError!void {
        const owner = dict.getString("O") orelse return error.UnsupportedEncryption;
        const permissions = dict.getInt("P") orelse return error.UnsupportedEncryption;
        if (owner.len < 32 or user.len < 16) return error.UnsupportedEncryption;

        var md5 = Md5.init(.{});
        md5.update(&padding);
        md5.update(owner[0..32]);
        var p: [4]u8 = undefined;
        // Some writers store /P unsigned, so keep only its low 32 bits.
        std.mem.writeInt(u32, &p, @truncate(@as(u64, @bitCast(permissions))), .little);
        md5.update(&p);
        md5.update(id);
        if (revision >= 4) {
            const metadata = dict.get("EncryptMetadata") orelse Object{ .boolean = true };
            if (metadata == .boolean and !metadata.boolean) md5.update(&[4]u8{ 0xFF, 0xFF, 0xFF, 0xFF });
        }
        var digest: [16]u8 = undefined;
        md5.final(&digest);
        if (revision >= 3) {
            for (0..50) |_| {
                var next: [16]u8 = undefined;
                Md5.hash(digest[0..self.key_len], &next, .{});
                digest = next;
            }
        }
        @memcpy(self.key[0..self.key_len], digest[0..self.key_len]);

        if (revision == 2) {
            if (user.len < 32) return error.UnsupportedEncryption;
            var expected = padding;
            rc4(self.key[0..self.key_len], &expected);
            if (!std.mem.eql(u8, &expected, user[0..32])) return error.PasswordRequired;
            return;
        }
        var expected: [16]u8 = undefined;
        md5 = Md5.init(.{});
        md5.update(&padding);
        md5.update(id);
        md5.final(&expected);
        for (0..20) |round| {
            var key: [16]u8 = undefined;
            for (key[0..self.key_len], self.key[0..self.key_len]) |*out, byte| out.* = byte ^ @as(u8, @intCast(round));
            rc4(key[0..self.key_len], &expected);
        }
        if (!std.mem.eql(u8, &expected, user[0..16])) return error.PasswordRequired;
    }

    /// ISO 32000-2, algorithm 2.A. /U holds a hash and two salts, and /UE the
    /// file key, encrypted with a key made from the password.
    fn openAes256(self: *Decryptor, dict: Object.Dict, user: []const u8, revision: i64) CryptError!void {
        const wrapped = dict.getString("UE") orelse return error.UnsupportedEncryption;
        if (user.len < 48 or wrapped.len < 32) return error.UnsupportedEncryption;
        if (!std.mem.eql(u8, &emptyPasswordHash(user[32..40], revision), user[0..32])) return error.PasswordRequired;
        self.key = wrapped[0..32].*;
        cbcDecrypt(Aes256, emptyPasswordHash(user[40..48], revision), @splat(0), &self.key);
    }

    /// Decrypt the strings and stream data of a freshly parsed indirect object.
    /// Arrays and dictionaries are changed in place. `data` is the whole file.
    pub fn decryptObject(self: *const Decryptor, allocator: std.mem.Allocator, data: []const u8, object: Object, num: u32, gen: u16) error{OutOfMemory}!Object {
        switch (object) {
            .string => |s| return .{ .string = try self.decryptBytes(allocator, self.strings, s, num, gen) },
            .hex_string => |s| return .{ .hex_string = try self.decryptBytes(allocator, self.strings, s, num, gen) },
            .array => |items| {
                for (items) |*item| item.* = try self.decryptObject(allocator, data, item.*, num, gen);
                return object;
            },
            .dict => |dict| {
                for (dict.entries) |*entry| entry.value = try self.decryptObject(allocator, data, entry.value, num, gen);
                return object;
            },
            .stream => |stream| {
                // Cross-reference streams are never encrypted.
                if (stream.dict.getName("Type")) |kind| {
                    if (std.mem.eql(u8, kind, "XRef")) return object;
                }
                _ = try self.decryptObject(allocator, data, .{ .dict = stream.dict }, num, gen);
                // A stream can name its own crypt filter, by default Identity.
                if (usesCryptFilter(stream.dict)) return object;
                const bytes = if (stream.dict.getInt("Length") == null) untrimmed(data, stream.data) else stream.data;
                return .{ .stream = .{
                    .dict = stream.dict,
                    .data = try self.decryptBytes(allocator, self.streams, bytes, num, gen),
                } };
            },
            else => return object,
        }
    }

    fn decryptBytes(self: *const Decryptor, allocator: std.mem.Allocator, method: Method, bytes: []const u8, num: u32, gen: u16) error{OutOfMemory}![]const u8 {
        if (method == .identity or bytes.len == 0) return bytes;
        if (method == .rc4) {
            const out = try allocator.dupe(u8, bytes);
            const key = self.objectKey(num, gen, false);
            rc4(key[0..@min(self.key_len + 5, 16)], out);
            return out;
        }
        // An initialization vector, then whole blocks.
        if (bytes.len < 32) return bytes[0..0];
        const out = try allocator.dupe(u8, bytes[16 .. bytes.len - bytes.len % 16]);
        const iv = bytes[0..16].*;
        if (method == .aes128) {
            cbcDecrypt(Aes128, self.objectKey(num, gen, true), iv, out);
        } else {
            cbcDecrypt(Aes256, self.key, iv, out);
        }
        const pad = out[out.len - 1];
        return if (pad >= 1 and pad <= 16) out[0 .. out.len - pad] else out;
    }

    /// Algorithm 1: each object has its own key.
    fn objectKey(self: *const Decryptor, num: u32, gen: u16, aes: bool) [16]u8 {
        var md5 = Md5.init(.{});
        md5.update(self.key[0..self.key_len]);
        var suffix: [5]u8 = undefined;
        std.mem.writeInt(u24, suffix[0..3], @truncate(num), .little);
        std.mem.writeInt(u16, suffix[3..5], gen, .little);
        md5.update(&suffix);
        if (aes) md5.update("sAlT");
        var key: [16]u8 = undefined;
        md5.final(&key);
        return key;
    }
};

fn cryptFilter(dict: Object.Dict, use: []const u8, version: i64) CryptError!Method {
    const name = dict.getName(use) orelse return .identity;
    if (std.mem.eql(u8, name, "Identity")) return .identity;
    const filters = dict.getDict("CF") orelse return error.UnsupportedEncryption;
    const filter = filters.getDict(name) orelse return error.UnsupportedEncryption;
    const method = filter.getName("CFM") orelse return error.UnsupportedEncryption;
    if (version == 4 and std.mem.eql(u8, method, "V2")) return .rc4;
    if (version == 4 and std.mem.eql(u8, method, "AESV2")) return .aes128;
    if (version == 5 and std.mem.eql(u8, method, "AESV3")) return .aes256;
    return error.UnsupportedEncryption;
}

fn usesCryptFilter(dict: Object.Dict) bool {
    const filter = dict.get("Filter") orelse return false;
    const first = if (filter == .array and filter.array.len > 0) filter.array[0] else filter;
    return first == .name and std.mem.eql(u8, first.name, "Crypt");
}

/// Without a direct /Length the parser ends the stream before any white space
/// ahead of "endstream". In encrypted data those bytes can be part of a block.
fn untrimmed(data: []const u8, bytes: []const u8) []const u8 {
    const start = @intFromPtr(bytes.ptr) -% @intFromPtr(data.ptr);
    if (start > data.len or bytes.len > data.len - start) return bytes;
    var end = start + bytes.len;
    while (end < data.len and std.ascii.isWhitespace(data[end])) end += 1;
    if (!std.mem.startsWith(u8, data[end..], "endstream")) return bytes;
    // The end-of-line marker before "endstream" is not data.
    if (end > start + bytes.len and data[end - 1] == '\n') end -= 1;
    if (end > start + bytes.len and data[end - 1] == '\r') end -= 1;
    return data[start..end];
}

fn rc4(key: []const u8, bytes: []u8) void {
    var state: [256]u8 = undefined;
    for (&state, 0..) |*s, i| s.* = @intCast(i);
    var j: u8 = 0;
    for (0..256) |i| {
        j = j +% state[i] +% key[i % key.len];
        std.mem.swap(u8, &state[i], &state[j]);
    }
    var i: u8 = 0;
    j = 0;
    for (bytes) |*byte| {
        i +%= 1;
        j +%= state[i];
        std.mem.swap(u8, &state[i], &state[j]);
        byte.* ^= state[state[i] +% state[j]];
    }
}

/// `bytes` is a whole number of blocks.
fn cbcDecrypt(comptime Aes: type, key: [Aes.key_bits / 8]u8, iv: [16]u8, bytes: []u8) void {
    const aes = Aes.initDec(key);
    var previous = iv;
    var pos: usize = 0;
    while (pos + 16 <= bytes.len) : (pos += 16) {
        const block = bytes[pos..][0..16];
        const encrypted = block.*;
        aes.decrypt(block, &encrypted);
        for (block, previous) |*byte, p| byte.* ^= p;
        previous = encrypted;
    }
}

/// ISO 32000-2, algorithm 2.B, for the empty user password.
fn emptyPasswordHash(salt: *const [8]u8, revision: i64) [32]u8 {
    var key: [64]u8 = undefined;
    sha2.Sha256.hash(salt, key[0..32], .{});
    if (revision == 5) return key[0..32].*;

    var len: usize = 32;
    var buffer: [64 * 64]u8 = undefined;
    var round: usize = 0;
    var last: usize = 0;
    while (round < 64 or last > round - 32) : (round += 1) {
        const text = buffer[0 .. 64 * len];
        for (0..64) |i| @memcpy(text[i * len ..][0..len], key[0..len]);
        const aes = Aes128.initEnc(key[0..16].*);
        var previous = key[16..32].*;
        var sum: usize = 0;
        var pos: usize = 0;
        while (pos < text.len) : (pos += 16) {
            const block = text[pos..][0..16];
            for (block, previous) |*byte, p| byte.* ^= p;
            const plain = block.*;
            aes.encrypt(block, &plain);
            previous = block.*;
            // 256 is 1 modulo 3, so the first block modulo 3 is its digit sum.
            if (pos == 0) for (block) |byte| {
                sum += byte;
            };
        }
        last = text[text.len - 1];
        switch (sum % 3) {
            0 => {
                len = 32;
                sha2.Sha256.hash(text, key[0..32], .{});
            },
            1 => {
                len = 48;
                sha2.Sha384.hash(text, key[0..48], .{});
            },
            else => {
                len = 64;
                sha2.Sha512.hash(text, key[0..64], .{});
            },
        }
    }
    return key[0..32].*;
}

test "RC4 known answer" {
    var text = "Plaintext".*;
    rc4("Key", &text);
    try std.testing.expectEqualSlices(u8, &.{ 0xBB, 0xF3, 0x16, 0xE8, 0xD9, 0x40, 0xAF, 0x0A, 0xD3 }, &text);
}
