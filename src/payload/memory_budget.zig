const std = @import("std");
const Operation = @import("extract_plan.zig").Operation;
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const mib = 1024 * 1024;
pub const capacity = 256 * mib;
// Two streaming buffers, source paths and stack scratch. libbz2 uses at
// most ~3.7 MiB for a level-9 decompressor, outside the Zig allocator.
const scratch = mib;
const bz_workspace = 4 * mib;

pub const Budget = struct {
    remaining: usize = capacity,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,

    pub fn acquire(self: *Budget, io: std.Io, parent: Allocator, op: Operation) Lease {
        const bz = op.op_type == .REPLACE_BZ or op.op_type == .SOURCE_BSDIFF;
        const fixed = scratch + @as(usize, if (bz) bz_workspace else 0);
        // Reserve before decoding, never while holding a partial reservation.
        // XZ grows a block via realloc; BSDIFF holds the source, patch,
        // control, diff, extra and result concurrently.
        const estimate: u64 = switch (op.op_type) {
            .REPLACE_XZ => op.blob_length +| (op.expected_uncompressed *| 3) +| 2 * mib,
            .ZSTD => op.blob_length +| std.compress.zstd.default_window_len +| std.compress.zstd.block_size_max,
            .SOURCE_BSDIFF => op.blob_length +| op.src_length +| (op.expected_uncompressed *| 6) +| 8 * mib,
            else => 0,
        };
        const heap: usize = @intCast(@min(estimate, capacity - fixed));
        const reserved = heap + fixed;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.remaining < reserved) self.changed.waitUncancelable(io, &self.mutex);
        self.remaining -= reserved;
        return .{ .budget = self, .parent = parent, .reserved = reserved, .available = heap };
    }
};

// Only the owning worker allocates from this lease. The allocator enforces
// the reservation even when a codec requests more than the manifest implies.
pub const Lease = struct {
    budget: *Budget,
    parent: Allocator,
    reserved: usize,
    available: usize,
    exhausted: bool = false,

    pub fn release(self: *Lease, io: std.Io) void {
        const b = self.budget;
        b.mutex.lockUncancelable(io);
        defer b.mutex.unlock(io);
        b.remaining += self.reserved;
        b.changed.broadcast(io);
    }

    pub fn allocator(self: *Lease) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const self: *Lease = @ptrCast(@alignCast(ctx));
        if (len > self.available) {
            self.exhausted = true;
            return null;
        }
        const ptr = self.parent.rawAlloc(len, alignment, ra) orelse return null;
        self.available -= len;
        return ptr;
    }

    fn resize(ctx: *anyopaque, buf: []u8, alignment: Alignment, len: usize, ra: usize) bool {
        const self: *Lease = @ptrCast(@alignCast(ctx));
        if (len > self.available + buf.len) return false;
        if (!self.parent.rawResize(buf, alignment, len, ra)) return false;
        self.available = self.available + buf.len - len;
        return true;
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: Alignment, ra: usize) void {
        const self: *Lease = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(buf, alignment, ra);
        self.available += buf.len;
    }
};

test "oversized decoder requests fail without leaking the reservation" {
    var budget = Budget{};
    var lease = budget.acquire(std.testing.io, std.testing.allocator, .{
        .op_type = .REPLACE_XZ,
        .blob_length = 128,
        .blob_offset = 0,
        .expected_uncompressed = 4096,
        .extents = &.{},
        .src_extents = &.{},
        .src_length = 0,
        .sha256 = null,
        .src_sha256 = null,
    });
    const a = lease.allocator();
    const initial = lease.available;
    const buf = try a.alloc(u8, 1024);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, initial));
    a.free(buf);
    try std.testing.expectEqual(initial, lease.available);
    lease.release(std.testing.io);
    try std.testing.expectEqual(capacity, budget.remaining);
}
