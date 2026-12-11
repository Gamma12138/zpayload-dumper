const std = @import("std");
const errors = @import("../errors.zig");
const bzip2 = @import("../compress/bzip2/root.zig");

pub const Error = errors.AppError;

fn offtin(buf: *const [8]u8) i64 {
    var y: i64 = @intCast(buf[7] & 0x7F);
    y = y * 256 + @as(i64, buf[6]);
    y = y * 256 + @as(i64, buf[5]);
    y = y * 256 + @as(i64, buf[4]);
    y = y * 256 + @as(i64, buf[3]);
    y = y * 256 + @as(i64, buf[2]);
    y = y * 256 + @as(i64, buf[1]);
    y = y * 256 + @as(i64, buf[0]);
    if (buf[7] & 0x80 != 0) y = -y;
    return y;
}

/// Decompress a bzip2-compressed block into a newly-allocated buffer.
fn decompressBz2Block(allocator: std.mem.Allocator, input: []const u8) Error![]u8 {
    var reader = std.Io.Reader.fixed(input);
    var result = std.Io.Writer.Allocating.init(allocator);
    defer result.deinit();
    const n = bzip2.decode(allocator, &reader, &result.writer) catch |err| {
        // A fixed input cannot fail I/O; the allocating writer ran out of space.
        return if (err == error.IoFailure) error.OutOfMemory else err;
    };
    if (reader.bufferedLen() != 0 or n != result.written().len) return error.Bzip2DecompressFailed;
    return result.toOwnedSlice();
}

/// Apply a bsdiff40 patch in memory.
/// `old` is the source data, `patch` is the patch data.
/// Returns an allocator-owned buffer containing the patched output.
pub fn applyPatch(
    allocator: std.mem.Allocator,
    old: []const u8,
    patch: []const u8,
    expected_newsize: usize,
) Error![]u8 {
    if (patch.len < 32) return error.Bzip2DecompressFailed;

    const magic = "BSDIFF40";
    if (!std.mem.eql(u8, patch[0..8], magic)) return error.Bzip2DecompressFailed;

    const ctrl_len = offtin(patch[8..16]);
    const diff_len = offtin(patch[16..24]);
    const newsize_i64 = offtin(patch[24..32]);

    if (ctrl_len < 0 or diff_len < 0 or newsize_i64 < 0) return error.Bzip2DecompressFailed;
    const newsize: usize = @intCast(newsize_i64);
    if (newsize != expected_newsize) return error.Bzip2DecompressFailed;

    const header_size: usize = 32;
    const ctrl_size: usize = @intCast(ctrl_len);
    const diff_size: usize = @intCast(diff_len);

    if (ctrl_size > patch.len - header_size) return error.Bzip2DecompressFailed;
    if (diff_size > patch.len - header_size - ctrl_size) return error.Bzip2DecompressFailed;

    const ctrl_block = patch[header_size .. header_size + ctrl_size];
    const diff_block = patch[header_size + ctrl_size .. header_size + ctrl_size + diff_size];
    const extra_block = patch[header_size + ctrl_size + diff_size ..];

    // Decompress control, diff, and extra blocks.
    const ctrl = try decompressBz2Block(allocator, ctrl_block);
    defer allocator.free(ctrl);
    const diff = try decompressBz2Block(allocator, diff_block);
    defer allocator.free(diff);
    const extra = try decompressBz2Block(allocator, extra_block);
    defer allocator.free(extra);

    const out = allocator.alloc(u8, newsize) catch return error.OutOfMemory;
    errdefer allocator.free(out);

    var oldpos: i64 = 0;
    var newpos: usize = 0;
    var diff_pos: usize = 0;
    var extra_pos: usize = 0;
    var ctrl_pos: usize = 0;

    while (newpos < newsize) {
        if (ctrl_pos + 24 > ctrl.len) return error.Bzip2DecompressFailed;
        const add = offtin(ctrl[ctrl_pos..][0..8]);
        const copy = offtin(ctrl[ctrl_pos..][8..16]);
        const seek = offtin(ctrl[ctrl_pos..][16..24]);
        ctrl_pos += 24;

        if (add < 0 or copy < 0) return error.Bzip2DecompressFailed;
        const add_len: usize = @intCast(add);
        const copy_len: usize = @intCast(copy);
        if (add_len > newsize - newpos) return error.Bzip2DecompressFailed;
        if (add_len > diff.len - diff_pos) return error.Bzip2DecompressFailed;
        if (copy_len > newsize - newpos - add_len) return error.Bzip2DecompressFailed;
        if (copy_len > extra.len - extra_pos) return error.Bzip2DecompressFailed;

        // Diff bytes: old[i] + diff[i]
        for (0..add_len) |_| {
            const old_in_range = oldpos >= 0 and oldpos < old.len;
            const old_val = if (old_in_range) old[@intCast(oldpos)] else 0;
            out[newpos] = old_val +% diff[diff_pos];
            newpos += 1;
            oldpos = std.math.add(i64, oldpos, 1) catch return error.Bzip2DecompressFailed;
            diff_pos += 1;
        }

        // Extra bytes: absolute data
        for (0..copy_len) |_| {
            out[newpos] = extra[extra_pos];
            newpos += 1;
            extra_pos += 1;
        }

        oldpos = std.math.add(i64, oldpos, seek) catch return error.Bzip2DecompressFailed;
    }

    return out;
}

// BSDIFF40 fixtures generated independently with Python's bz2.compress.
const extra_only = "425344494646343029000000000000000e000000000000000100000000000000" ++
    "425a68393141592653592be43cff000000400064082000218c8334d1095d38bb9229c284815f21e7f8" ++
    "425a683917724538509000000000425a6839314159265359e6ea3d9a00000002000010200021184682ee48a70a121cdd47b340";

test "applyPatch accepts a minimal valid extra-only patch" {
    const allocator = std.testing.allocator;

    var buf: [128]u8 = undefined;
    const patch = try std.fmt.hexToBytes(&buf, extra_only);

    const out = try applyPatch(allocator, "", patch, 1);
    defer allocator.free(out);

    try std.testing.expectEqualSlices(u8, "Z", out);
}

test "applyPatch stops on truncated bzip stream" {
    const a = std.testing.allocator;
    var buf: [128]u8 = undefined;
    const patch = try std.fmt.hexToBytes(&buf, extra_only);
    try std.testing.expectError(error.Bzip2DecompressFailed, applyPatch(a, "", patch[0 .. patch.len - 1], 1));
}

test "BSDIFF adds bytes modulo 256" {
    const a = std.testing.allocator;
    var buf: [128]u8 = undefined;
    const patch = try std.fmt.hexToBytes(&buf, "4253444946463430290000000000000025000000000000000200000000000000" ++
        "425a6839314159265359a90cb8a1000002600050000800200030cc0cf505ce2ee48a70a12152197142" ++
        "425a683931415926535924d36130000000400030002000210082b17724538509024d361300425a683917724538509000000000");
    const result = try applyPatch(a, "\x7f\xff", patch, 2);
    defer a.free(result);
    try std.testing.expectEqualSlices(u8, "\x80\x01", result);
}

test "applyPatch rejects truncated diff and extra data" {
    const allocator = std.testing.allocator;

    var buf: [128]u8 = undefined;
    const patch = try std.fmt.hexToBytes(&buf, "42534449464634302a000000000000000e000000000000000200000000000000" ++
        "425a68393141592653597d4ba14d00000440006808200030cd341268224da9c5dc914e14241f52e85340" ++
        "425a683917724538509000000000425a683917724538509000000000");

    try std.testing.expectError(error.Bzip2DecompressFailed, applyPatch(allocator, "", patch, 2));
}
