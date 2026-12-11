const std = @import("std");
const errors = @import("../errors.zig");

pub const Error = errors.AppError;
pub const fallback_tmp_base = ".tmp";

const StatVfs = extern struct {
    f_bsize: u64,
    f_frsize: u64,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_favail: u64,
    f_fsid: u64,
    f_flag: u64,
    f_namemax: u64,
    __f_spare: [6]c_int,
};

extern "c" fn statvfs(path: [*:0]const u8, buf: *StatVfs) c_int;

fn identity(path: []const u8) Error!?std.os.linux.Statx {
    const linux = std.os.linux;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.mem.printSentinel(&buf, "{s}", .{path}, 0) catch return error.IoFailure;
    var st: linux.Statx = undefined;
    switch (linux.errno(linux.statx(linux.AT.FDCWD, z.ptr, 0, .{ .INO = true }, &st))) {
        .SUCCESS => return st,
        .NOENT => return null,
        else => return error.IoFailure,
    }
}

pub fn sameFile(first: []const u8, second: []const u8) Error!bool {
    const a = try identity(first) orelse return false;
    const b = try identity(second) orelse return false;
    return a.ino == b.ino and a.dev_major == b.dev_major and a.dev_minor == b.dev_minor;
}

pub fn defaultTestTempBase() []const u8 {
    return fallback_tmp_base;
}

pub fn tempDirectorySuggestion() []const u8 {
    return "create ./.tmp or ensure the current directory is writable";
}

pub fn tempEnvironmentDescription() []const u8 {
    return "Temporary extraction base for zip/tar input (current working directory)";
}

pub fn joinOwned(allocator: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    return std.fs.path.join(allocator, parts);
}

pub fn availableBytes(path: []const u8) Error!u64 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.mem.printSentinel(&path_buf, "{s}", .{path}, 0) catch return error.IoFailure;
    var buf: StatVfs = undefined;
    if (statvfs(path_z.ptr, &buf) != 0) return error.IoFailure;
    return buf.f_bavail * buf.f_frsize;
}
