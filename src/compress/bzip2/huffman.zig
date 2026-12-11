const std = @import("std");
const Error = @import("../../errors.zig").AppError;
const invalid = error.Bzip2DecompressFailed;

/// Most-significant bit first. Only fetch whole bytes needed by the request,
/// so a block boundary can occur at any bit offset.
pub const Bits = struct {
    reader: *std.Io.Reader,
    value: u64 = 0,
    left: u6 = 0,

    pub inline fn take(self: *Bits, n: u6) Error!u64 {
        std.debug.assert(n <= 48);
        while (self.left < n) {
            const byte = self.reader.takeByte() catch |err| switch (err) {
                error.EndOfStream => return invalid,
                error.ReadFailed => return error.IoFailure,
            };
            self.value = (self.value << 8) | byte;
            self.left += 8;
        }
        self.left -= n;
        return (self.value >> self.left) & ((@as(u64, 1) << n) - 1);
    }
};

pub const Table = struct {
    // Sorted canonical symbols, with an exclusive upper bound per code length.
    symbols: [258]u16 = undefined,
    upper: [21]u32 = undefined,
    end: [21]u16 = undefined,
    shortest: u6 = 20,
    longest: u6 = 0,

    pub fn read(bits: *Bits, size: usize) Error!Table {
        var table = Table{};
        var lengths: [258]u6 = undefined;
        var length: u6 = @intCast(try bits.take(5));
        for (lengths[0..size]) |*item| {
            while (true) {
                if (length == 0 or length > 20) return invalid;
                if (try bits.take(1) == 0) break;
                if (try bits.take(1) == 0) length += 1 else length -= 1;
            }
            item.* = length;
            table.shortest = @min(table.shortest, length);
            table.longest = @max(table.longest, length);
        }
        var code: u32 = 0;
        var count: u16 = 0;
        for (1..table.longest + 1) |width| {
            code <<= 1;
            for (lengths[0..size], 0..) |len, symbol| {
                if (len != width) continue;
                table.symbols[count] = @intCast(symbol);
                count += 1;
                code += 1;
            }
            if (code > @as(u32, 1) << @intCast(width)) return invalid;
            table.upper[width] = code;
            table.end[width] = count;
        }
        return table;
    }

    pub fn decode(self: *const Table, bits: *Bits) Error!usize {
        var width = self.shortest;
        var code: u32 = @intCast(try bits.take(width));
        while (code >= self.upper[width]) {
            if (width == self.longest) return invalid;
            code = (code << 1) | @as(u32, @intCast(try bits.take(1)));
            width += 1;
        }
        return self.symbols[self.end[width] - (self.upper[width] - code)];
    }
};
