const std = @import("std");
const platform = @import("../utils/platform.zig");
const progress = @import("progress.zig");
const plan = @import("extract_plan.zig");
const memory = @import("memory_budget.zig");
const Partition = @import("partition.zig").Partition;
const Context = @import("operation.zig").Context;
pub const Error = @import("../errors.zig").AppError;

const Task = struct { partition: usize, operation: usize };

const Pool = struct {
    allocator: std.mem.Allocator,
    context: Context,
    partitions: []Partition,
    tracker: *progress.ProgressTracker,
    collector: *progress.ErrorCollector,
    budget: memory.Budget = .{},
    mutex: std.Io.Mutex = .init,
    next: Task = .{ .partition = 0, .operation = 0 },

    // The plan already guarantees disjoint output ranges. Claim each operation
    // once without building an additional queue or retaining completed blobs.
    fn claim(self: *Pool) ?Task {
        const io = self.context.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.next.partition < self.partitions.len) {
            const task = self.next;
            const part = &self.partitions[task.partition];
            if (!part.failed and task.operation < part.job.total_operations) {
                if (task.operation == 0) self.tracker.markRunning(task.partition);
                self.next.operation += 1;
                return task;
            }
            self.next = .{ .partition = task.partition + 1, .operation = 0 };
        }
        return null;
    }

    fn execute(self: *Pool, task: Task) Error!void {
        const part = &self.partitions[task.partition];
        const op = part.job.operations[task.operation];
        var lease = self.budget.acquire(self.context.io, self.allocator, op);
        defer lease.release(self.context.io);
        self.context.execute(lease.allocator(), part.file, part.job.name, op) catch |err| {
            return if (lease.exhausted) error.OutOfMemory else err;
        };
    }

    fn worker(self: *Pool) void {
        const io = self.context.io;
        while (self.claim()) |task| {
            const part = &self.partitions[task.partition];
            const result = self.execute(task);
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (part.failed) continue;
            if (result) |_| {
                part.completed += 1;
                self.tracker.updateOps(task.partition, part.completed);
            } else |err| {
                part.failed = true;
                self.tracker.markFailed(task.partition);
                const hint = if (err == error.MissingOldImage) " (provide source images with --old <dir>)" else "";
                const msg = self.allocator.print("failed to process {s} op{d}: {s}{s}", .{
                    part.job.name, task.operation, @errorName(err), hint,
                }) catch {
                    self.collector.markDropped();
                    continue;
                };
                self.collector.addOwned(msg);
            }
        }
    }

    fn runWorkers(self: *Pool, count: usize) Error!void {
        const threads = try self.allocator.alloc(std.Thread, count);
        defer self.allocator.free(threads);
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        for (threads) |*thread| {
            thread.* = std.Thread.spawn(.{}, worker, .{self}) catch {
                self.mutex.lockUncancelable(self.context.io);
                self.next.partition = self.partitions.len;
                self.mutex.unlock(self.context.io);
                return error.IoFailure;
            };
            started += 1;
        }
    }
};

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    payload_file: std.Io.File,
    extraction: *const plan.Plan,
    output_dir: []const u8,
    concurrency: usize,
    tracker: *progress.ProgressTracker,
    collector: *progress.ErrorCollector,
    old_dir: ?[]const u8,
    bsdiff_enabled: bool,
) Error!void {
    var required: u64 = 0;
    var tasks: usize = 0;
    const file_len = payload_file.length(io) catch return error.IoFailure;
    for (extraction.jobs) |job| {
        required = std.math.add(u64, required, job.total_output_bytes) catch return error.IntegerOverflow;
        tasks = std.math.add(usize, tasks, job.total_operations) catch return error.IntegerOverflow;
        for (job.operations) |op| {
            if (op.blob_length != 0 and op.blob_offset + op.blob_length > file_len) return error.DecodeFailed;
        }
    }
    const available = platform.availableBytes(output_dir) catch |err| {
        collector.addOwned(try allocator.print("failed to check disk space for output directory '{s}'", .{output_dir}));
        return err;
    };
    if (available < required) {
        collector.addOwned(try allocator.print("insufficient disk space: output directory '{s}' requires {d} bytes but only {d} available", .{ output_dir, required, available }));
        return error.InsufficientDiskSpace;
    }

    var nonce: u128 = undefined;
    io.random(std.mem.asBytes(&nonce));
    const staging = try allocator.print("{s}/.zpayload-{x}", .{ output_dir, nonce });
    defer allocator.free(staging);
    const cwd = std.Io.Dir.cwd();
    cwd.createDir(io, staging, .fromMode(0o700)) catch return error.TempDirectoryCreateFailed;
    defer cwd.deleteTree(io, staging) catch |err| {
        std.log.warn("failed to cleanup extraction directory '{s}': {}", .{ staging, err });
    };

    const parts = try allocator.alloc(Partition, extraction.jobs.len);
    defer allocator.free(parts);
    var initialized: usize = 0;
    defer for (parts[0..initialized]) |part| part.deinit(allocator, io);
    for (parts, extraction.jobs) |*part, job| {
        part.* = try Partition.init(allocator, io, job, output_dir, staging, old_dir, collector);
        initialized += 1;
    }
    var pool = Pool{
        .allocator = allocator,
        .context = .{ .io = io, .payload = payload_file, .old_dir = old_dir, .bsdiff_enabled = bsdiff_enabled },
        .partitions = parts,
        .tracker = tracker,
        .collector = collector,
    };
    try pool.runWorkers(@min(concurrency, tasks));
    if (collector.hasErrors()) return error.ExtractFailed;

    // Validate the entire set before replacing even one existing image.
    for (parts, 0..) |part, idx| {
        part.verify(allocator, io, collector) catch |err| {
            tracker.markFailed(idx);
            return err;
        };
    }
    for (parts, 0..) |part, idx| {
        cwd.rename(part.staged, cwd, part.path, io) catch {
            tracker.markFailed(idx);
            return error.IoFailure;
        };
        tracker.markDone(idx);
    }
}
