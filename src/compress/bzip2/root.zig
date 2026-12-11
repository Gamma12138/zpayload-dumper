const std = @import("std");
const Error = @import("../../errors.zig").AppError;
const huffman = @import("huffman.zig");
const Mask = @import("random.zig").Mask;
const Crc = std.hash.crc.@"CRC-32/BZIP2";
const invalid = error.Bzip2DecompressFailed;
pub const workspace = 900_000 * @sizeOf(u32);

/// Decode exactly one bzip2 stream, using one reusable inverse BWT table.
pub fn decode(a: std.mem.Allocator, reader: *std.Io.Reader, writer: *std.Io.Writer) Error!usize {
    var bits = huffman.Bits{ .reader = reader };
    if (try bits.take(24) != 0x425a68) return invalid;
    const level = try bits.take(8);
    if (level < '1' or level > '9') return invalid;
    var table: []u32 = &.{};
    defer a.free(table);
    var combined: u32 = 0;
    var total: usize = 0;
    while (true) {
        switch (try bits.take(48)) {
            0x177245385090 => {
                if (try bits.take(32) != combined) return invalid;
                if (try bits.take(bits.left) != 0) return invalid;
                return total;
            },
            0x314159265359 => {},
            else => return invalid,
        }
        const expected: u32 = @intCast(try bits.take(32));
        const randomized = try bits.take(1) != 0;
        const origin: usize = @intCast(try bits.take(24));
        if (table.len == 0) table = try a.alloc(u32, @intCast((level - '0') * 100_000));
        const block = try readBlock(&bits, table);
        if (origin >= block.len) return invalid;
        const size = try emit(block, origin, randomized, writer, expected);
        total = std.math.add(usize, total, size) catch return error.IntegerOverflow;
        combined = std.math.rotl(u32, combined, 1) ^ expected;
    }
}

fn moveToFront(list: []u8, i: usize) u8 {
    const value = list[i];
    @memmove(list[1 .. i + 1], list[0..i]);
    list[0] = value;
    return value;
}

fn readBlock(bits: *huffman.Bits, table: []u32) Error![]u32 {
    var alphabet: [256]u8 = undefined;
    var used: usize = 0;
    const groups = try bits.take(16);
    for (0..16) |group| {
        if ((groups >> @intCast(15 - group)) & 1 == 0) continue;
        for (0..16) |i| {
            if (try bits.take(1) == 0) continue;
            alphabet[used] = @intCast(16 * group + i);
            used += 1;
        }
    }
    if (used == 0) return invalid;
    const num_tables: usize = @intCast(try bits.take(3));
    if (num_tables < 2 or num_tables > 6) return invalid;
    const count: usize = @intCast(try bits.take(15));
    if (count == 0) return invalid;
    var selectors: [32767]u8 = undefined;
    var order = [_]u8{ 0, 1, 2, 3, 4, 5 };
    for (selectors[0..count]) |*selector| {
        var index: usize = 0;
        while (try bits.take(1) != 0) {
            index += 1;
            if (index >= num_tables) return invalid;
        }
        selector.* = moveToFront(&order, index);
    }
    var codes: [6]huffman.Table = undefined;
    for (codes[0..num_tables]) |*code| code.* = try huffman.Table.read(bits, used + 2);

    // RUNA/RUNB encode the length of a run of MTF index zero in
    // bijective base two, least-significant digit first.
    var len: usize = 0;
    var weight: usize = 1;
    var frequencies: [256]u32 = @splat(0);
    groups_loop: for (selectors[0..count]) |selector| {
        for (0..50) |_| {
            const symbol = try codes[selector].decode(bits);
            if (symbol == used + 1) break :groups_loop;
            const run = if (symbol < 2) (symbol + 1) * weight else 1;
            if (run > table.len - len) return invalid;
            const byte = if (symbol < 2) alphabet[0] else moveToFront(alphabet[0..used], symbol - 1);
            weight = if (symbol < 2) weight * 2 else 1;
            frequencies[byte] += @intCast(run);
            @memset(table[len..][0..run], byte);
            len += run;
        }
    } else return invalid;

    // The low byte is the last BWT column. Stable counting sort places
    // the inverse permutation in the upper 24 bits of the same allocation.
    var start: u32 = 0;
    for (&frequencies) |*freq| {
        const n = freq.*;
        freq.* = start;
        start += n;
    }
    for (table[0..len], 0..) |entry, i| {
        const byte: u8 = @truncate(entry);
        table[frequencies[byte]] |= @as(u32, @intCast(i)) << 8;
        frequencies[byte] += 1;
    }
    return table[0..len];
}

fn emit(block: []const u32, origin: usize, randomized: bool, writer: *std.Io.Writer, expected: u32) Error!usize {
    var crc = Crc.init();
    var mask = Mask{};
    var pos = block[origin] >> 8;
    var last: u8 = 0;
    var repeated: usize = 0;
    var buf: [64 * 1024]u8 = undefined;
    var len: usize = 0;
    var total: usize = 0;
    for (0..block.len) |_| {
        const entry = block[pos];
        pos = entry >> 8;
        var byte: u8 = @truncate(entry);
        if (randomized) byte ^= mask.next();
        if (len > buf.len - 255) {
            crc.update(buf[0..len]);
            writer.writeAll(buf[0..len]) catch return error.IoFailure;
            total += len;
            len = 0;
        }
        // The byte following four equal literals is an extra repeat count.
        if (repeated == 4) {
            @memset(buf[len..][0..byte], last);
            len += byte;
            repeated = 0;
        } else {
            buf[len] = byte;
            len += 1;
            repeated = if (byte == last) repeated + 1 else 1;
            last = byte;
        }
    }
    if (repeated == 4) return invalid;
    crc.update(buf[0..len]);
    if (crc.final() != expected) return invalid;
    writer.writeAll(buf[0..len]) catch return error.IoFailure;
    return total + len;
}

fn checkPattern(hex: []const u8, pattern: []const u8, repeats: usize) !void {
    var storage: [128]u8 = undefined;
    var reader = std.Io.Reader.fixed(try std.fmt.hexToBytes(&storage, hex));
    var writer = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer writer.deinit();
    const size = try decode(std.testing.allocator, &reader, &writer.writer);
    try std.testing.expectEqual(pattern.len * repeats, size);
    for (0..repeats) |i| try std.testing.expectEqualSlices(u8, pattern, writer.written()[i * pattern.len ..][0..pattern.len]);
}

test "legacy randomized block flips a bit after 618 bytes" {
    try checkPattern("425a6839314159265359fc30145d80005f81003800200030cc09aa69b141a9078bb9229c28487e180a2e80", "ab", 500);
}

test "three unaligned level-one blocks with combined CRC" {
    try checkPattern("425a68313141592653595a0b37e400411701003800200030cc0529a6aa4207552103552103cc50564994d65682cdf9001045c0400e0008000c33014a69aa9081d54840d54840f314159265359c1367f1200068881003800200030cc0529a64425c884b2212f1772453850901d0ccf4b0", "abc", 70000);
}

test "decode repetitive data, reject bad CRC and all truncated prefixes" {
    var storage: [64]u8 = undefined;
    const data = try std.fmt.hexToBytes(&storage, "425a68393141592653590ecc50d10007cf81003001200030cc09aa69aa906a906a842f1772453850900ecc50d1");
    var buf: [6000]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    var reader = std.Io.Reader.fixed(data);
    try std.testing.expectEqual(buf.len, try decode(std.testing.allocator, &reader, &writer));
    for (0..1000) |i| try std.testing.expectEqualStrings("banana", buf[i * 6 ..][0..6]);
    for (0..data.len) |len| {
        reader = .fixed(data[0..len]);
        writer = .fixed(&buf);
        try std.testing.expectError(invalid, decode(std.testing.allocator, &reader, &writer));
    }
    for ([_]usize{ 10, data.len - 1 }) |i| {
        data[i] ^= 1;
        defer data[i] ^= 1;
        reader = .fixed(data);
        writer = .fixed(&buf);
        try std.testing.expectError(invalid, decode(std.testing.allocator, &reader, &writer));
    }
}
