const std = @import("std");
const compress = @import("../compress/root.zig");
const bsdiff = @import("bsdiff.zig");
const plan = @import("extract_plan.zig");
const ExtentCursor = @import("extent_writer.zig").ExtentCursor;
const Error = @import("../errors.zig").AppError;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Context = struct {
    io: std.Io,
    payload: std.Io.File,
    old_dir: ?[]const u8,
    bsdiff_enabled: bool,

    // Every destination is a disjoint range of a newly sized staging file.
    // A failed hash invalidates the entire file before publication.
    pub fn execute(self: Context, a: std.mem.Allocator, file: std.Io.File, name: []const u8, op: plan.Operation) Error!void {
        var input: [compress.chunk_size]u8 = undefined;
        var output: [compress.chunk_size]u8 = undefined;
        var hash = Sha256.init(.{});
        var cursor = ExtentCursor.init(op.extents, op.expected_uncompressed, file, self.io);
        var sink = cursor.writer();
        const w = &sink.writer;
        const result = switch (op.op_type) {
            .REPLACE => compress.copyRawToWriter(self.payload, self.io, op.blob_offset, op.blob_length, &hash, w, &input),
            .REPLACE_XZ => compress.decompressXzToWriter(self.payload, self.io, op.blob_offset, op.blob_length, &hash, w, a),
            .REPLACE_BZ => compress.decompressBz2ToWriter(self.payload, self.io, op.blob_offset, op.blob_length, &hash, w, &input, &output),
            .ZSTD => compress.decompressZstdToWriter(self.payload, self.io, op.blob_offset, op.blob_length, &hash, w, a),
            .ZERO => {
                // Holes in a fresh file already read as zero. Hash any attached
                // blob without allocating or writing the expanded range.
                var discard = std.Io.Writer.Discarding.init(&output);
                const consumed = try compress.copyRawToWriter(self.payload, self.io, op.blob_offset, op.blob_length, &hash, &discard.writer, &input);
                if (consumed != op.blob_length) return error.UnexpectedBytesWritten;
                return verifySha256Hash(op.sha256, &hash);
            },
            .SOURCE_COPY => self.readSource(name, op, w, &input),
            .SOURCE_BSDIFF => self.patch(a, name, op, w, &input),
            else => return error.UnhandledOperationType,
        };
        const n = result catch |err| return sink.err orelse err;
        if (n != op.expected_uncompressed) return error.UnexpectedBytesWritten;
        if (op.op_type != .SOURCE_BSDIFF) try verifySha256Hash(op.sha256, &hash);
        try cursor.finish();
    }

    fn readSource(self: Context, name: []const u8, op: plan.Operation, writer: *std.Io.Writer, buf: []u8) Error!usize {
        const dir = self.old_dir orelse return error.MissingOldImage;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "{s}/{s}.img", .{ dir, name }) catch return error.IoFailure;
        const file = std.Io.Dir.cwd().openFile(self.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return error.MissingOldImage,
            else => return error.IoFailure,
        };
        defer file.close(self.io);
        var hash = Sha256.init(.{});
        var total: usize = 0;
        for (op.src_extents) |range| {
            total += try compress.copyRawToWriter(file, self.io, range.offset_bytes, range.length_bytes, &hash, writer, buf);
        }
        try verifySha256Hash(op.src_sha256, &hash);
        return total;
    }

    fn patch(self: Context, a: std.mem.Allocator, name: []const u8, op: plan.Operation, writer: *std.Io.Writer, buf: []u8) Error!usize {
        if (!self.bsdiff_enabled) return error.UnhandledOperationType;
        const old = try a.alloc(u8, op.src_length);
        defer a.free(old);
        var source = std.Io.Writer.fixed(old);
        if (try self.readSource(name, op, &source, buf) != old.len) return error.UnexpectedBytesWritten;
        const blob = try a.alloc(u8, op.blob_length);
        defer a.free(blob);
        const n = self.payload.readPositionalAll(self.io, blob, op.blob_offset) catch return error.IoFailure;
        if (n != blob.len) return error.IoFailure;
        try verifySha256Bytes(op.sha256, blob);
        const data = try bsdiff.applyPatch(a, old, blob, op.expected_uncompressed);
        defer a.free(data);
        writer.writeAll(data) catch return error.IoFailure;
        return data.len;
    }
};

fn verifySha256Hash(expected: ?[]const u8, hasher: *Sha256) Error!void {
    const value = expected orelse return;
    var hash: [32]u8 = undefined;
    hasher.final(&hash);
    if (!std.mem.eql(u8, value, &hash)) return error.ChecksumMismatch;
}

fn verifySha256Bytes(expected: ?[]const u8, data: []const u8) Error!void {
    var hash = Sha256.init(.{});
    hash.update(data);
    try verifySha256Hash(expected, &hash);
}

test "verifySha256Bytes matches SOURCE_BSDIFF patch blob semantics" {
    var patch_hash: [32]u8 = undefined;
    Sha256.hash("patch-bytes", &patch_hash, .{});
    try verifySha256Bytes(&patch_hash, "patch-bytes");
    try std.testing.expectError(error.ChecksumMismatch, verifySha256Bytes(&patch_hash, "patched-output"));
}
