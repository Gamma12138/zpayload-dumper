const std = @import("std");
const errors = @import("../errors.zig");

const bzip2 = @import("bzip2/root.zig");

pub const Error = errors.AppError;
pub const chunk_size = 128 * 1024;

pub fn copyRawToWriter(
    file: std.Io.File,
    io: std.Io,
    offset: u64,
    compressed_len: u64,
    hasher: *std.crypto.hash.sha2.Sha256,
    writer: *std.Io.Writer,
    in_buf: []u8,
) Error!usize {
    var remaining = compressed_len;
    var pos = offset;
    var total_written: usize = 0;

    while (remaining > 0) {
        const n: usize = @intCast(@min(remaining, in_buf.len));
        try readPositionalExact(file, io, in_buf[0..n], pos);
        hasher.update(in_buf[0..n]);
        writer.writeAll(in_buf[0..n]) catch return error.IoFailure;
        total_written += n;
        remaining -= n;
        pos += n;
    }
    return total_written;
}

pub fn decompressBz2ToWriter(
    file: std.Io.File,
    io: std.Io,
    offset: u64,
    compressed_len: u64,
    hasher: *std.crypto.hash.sha2.Sha256,
    writer: *std.Io.Writer,
    in_buf: []u8,
    allocator: std.mem.Allocator,
) Error!usize {
    var source = file.reader(io, &.{});
    source.seekTo(offset) catch return error.IoFailure;
    var blob = source.interface.limited(.limited64(compressed_len), &.{});
    var hashed = blob.interface.hashed(hasher, in_buf);
    const n = try bzip2.decode(allocator, &hashed.reader, writer);
    if (blob.remaining != .nothing or hashed.reader.bufferedLen() != 0) return error.Bzip2DecompressFailed;
    return n;
}

pub fn decompressZstdToWriter(
    file: std.Io.File,
    io: std.Io,
    offset: u64,
    compressed_len: u64,
    hasher: *std.crypto.hash.sha2.Sha256,
    writer: *std.Io.Writer,
    allocator: std.mem.Allocator,
) Error!usize {
    const data = allocator.alloc(u8, compressed_len) catch return error.OutOfMemory;
    defer allocator.free(data);
    const zstd_buf = allocator.alloc(
        u8,
        std.compress.zstd.default_window_len + std.compress.zstd.block_size_max,
    ) catch return error.OutOfMemory;
    defer allocator.free(zstd_buf);

    try readPositionalExact(file, io, data, offset);
    hasher.update(data);

    var fixed_reader = std.Io.Reader.fixed(data);
    var decompress = std.compress.zstd.Decompress.init(&fixed_reader, zstd_buf, .{});
    return decompress.reader.streamRemaining(writer) catch return error.ZstdDecompressFailed;
}

pub fn decompressXzToWriter(
    file: std.Io.File,
    io: std.Io,
    offset: u64,
    compressed_len: u64,
    hasher: *std.crypto.hash.sha2.Sha256,
    writer: *std.Io.Writer,
    allocator: std.mem.Allocator,
) Error!usize {
    const data = allocator.alloc(u8, compressed_len) catch return error.OutOfMemory;
    defer allocator.free(data);

    try readPositionalExact(file, io, data, offset);
    hasher.update(data);

    var fixed_reader = std.Io.Reader.fixed(data);
    var decompress = std.compress.xz.Decompress.init(&fixed_reader, allocator, &.{}) catch return error.XzDecompressFailed;
    defer decompress.deinit();
    return decompress.reader.streamRemaining(writer) catch return error.XzDecompressFailed;
}

fn readPositionalExact(file: std.Io.File, io: std.Io, buf: []u8, offset: u64) Error!void {
    const read_count = file.readPositionalAll(io, buf, offset) catch return error.IoFailure;
    if (read_count != buf.len) return error.IoFailure;
}

test "copyRawToWriter returns IoFailure on truncated input" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_path = dir_buf[0..try tmp.dir.realPath(io, &dir_buf)];

    const path = try allocator.print("{s}/short.bin", .{dir_path});
    defer allocator.free(path);

    {
        var file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer file.close(io);
        var writer = file.writer(io, &.{});
        try writer.interface.writeAll("AB");
        try writer.flush();
    }

    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var out = std.Io.Writer.Allocating.init(allocator);
    defer out.deinit();
    var in_buf: [8]u8 = undefined;

    try std.testing.expectError(error.IoFailure, copyRawToWriter(file, io, 0, 4, &hasher, &out.writer, &in_buf));
}
