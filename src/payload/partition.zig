const std = @import("std");
const platform = @import("../utils/platform.zig");
const fs_hash = @import("../utils/fs_hash.zig");
const Error = @import("../errors.zig").AppError;
const Job = @import("extract_plan.zig").PartitionJob;
const Collector = @import("progress.zig").ErrorCollector;

pub const Partition = struct {
    job: Job,
    path: []const u8,
    staged: []const u8,
    file: std.Io.File,
    completed: usize = 0,
    failed: bool = false,

    pub fn init(a: std.mem.Allocator, io: std.Io, job: Job, output: []const u8, staging: []const u8, old_dir: ?[]const u8, collector: *Collector) Error!Partition {
        const path = try a.print("{s}/{s}.img", .{ output, job.name });
        errdefer a.free(path);
        if (old_dir) |dir| {
            const source = try a.print("{s}/{s}.img", .{ dir, job.name });
            defer a.free(source);
            if (try platform.sameFile(source, path)) {
                collector.addOwned(try a.print("source and output refer to the same image: {s}", .{source}));
                return error.Usage;
            }
        }
        const staged = try a.print("{s}/{d}.img", .{ staging, job.pidx });
        errdefer a.free(staged);
        const file = std.Io.Dir.cwd().createFile(io, staged, .{ .exclusive = true, .read = true }) catch return error.IoFailure;
        errdefer file.close(io);
        file.setLength(io, job.total_output_bytes) catch return error.IoFailure;
        return .{ .job = job, .path = path, .staged = staged, .file = file };
    }

    pub fn deinit(self: Partition, a: std.mem.Allocator, io: std.Io) void {
        self.file.close(io);
        a.free(self.path);
        a.free(self.staged);
    }

    pub fn verify(self: Partition, a: std.mem.Allocator, io: std.Io, collector: *Collector) Error!void {
        if (self.completed != self.job.total_operations) return error.ExtractFailed;
        const expected = self.job.sha256 orelse return;
        const digest = fs_hash.hashFile(a, io, self.file) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.IoFailure;
        };
        if (!std.mem.eql(u8, expected, &digest)) {
            collector.addOwned(try a.print("final SHA-256 mismatch: {s}", .{self.job.name}));
            return error.ChecksumMismatch;
        }
    }
};
