const std = @import("std");
const errors = @import("../errors.zig");

pub const Error = errors.AppError;
pub const fallback_tmp_base = ".tmp";

// Linux UAPI asm-generic/statfs.h. This is the kernel layout, not statvfs.
const StatFs = extern struct {
    f_type: u64,
    f_bsize: u64,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]u32,
    f_namelen: u64,
    f_frsize: u64,
    f_flags: u64,
    f_spare: [4]u64,
};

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
    const linux = std.os.linux;
    const arch = @import("builtin").cpu.arch;
    if (@sizeOf(usize) != 8 or arch == .mips64 or arch == .mips64el or arch == .s390x)
        @compileError("availableBytes requires the generic Linux 64-bit statfs ABI");
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.mem.printSentinel(&path_buf, "{s}", .{path}, 0) catch return error.IoFailure;
    var buf: StatFs = undefined;
    const result = linux.syscall2(.statfs, @intFromPtr(path_z.ptr), @intFromPtr(&buf));
    if (linux.errno(result) != .SUCCESS) return error.IoFailure;
    return std.math.mul(u64, buf.f_bavail, buf.f_frsize) catch return error.IntegerOverflow;
}
