const std = @import("std");
const errors = @import("../errors.zig");
const proto = @import("../proto/chromeos_update_engine.pb.zig");
const extent_writer = @import("extent_writer.zig");

pub const Extent = extent_writer.Extent;
pub const Error = errors.AppError;

pub const Operation = struct {
    op_type: proto.InstallOperation.Type,
    blob_offset: u64,
    blob_length: u64,
    expected_uncompressed: u64,
    extents: []const Extent,
    src_extents: []const Extent,
    src_length: u64,
    sha256: ?[]const u8,
    src_sha256: ?[]const u8,
};

pub const PartitionJob = struct {
    pidx: usize,
    name: []const u8,
    operations: []const Operation,
    total_output_bytes: u64,
    total_operations: usize,
    sha256: ?[]const u8 = null,
};

pub const Plan = struct {
    arena: std.heap.ArenaAllocator,
    jobs: []PartitionJob,

    pub fn deinit(self: *Plan) void {
        self.arena.deinit();
    }
};

const Layout = struct {
    ranges: []const Extent,
    bytes: u64,
};

fn layout(a: std.mem.Allocator, raw: []const proto.Extent, unit: u64, limit: ?u64) Error!Layout {
    const ranges = try a.alloc(Extent, raw.len);
    var count: usize = 0;
    var total: u64 = 0;
    var previous_end: u64 = 0;
    for (raw) |r| {
        const start = r.start_block orelse 0;
        const blocks = r.num_blocks orelse 0;
        if (blocks == 0) return error.InvalidDstExtents;
        const offset = try extent_writer.bytesForBlocks(start, unit);
        const len = try extent_writer.bytesForBlocks(blocks, unit);
        const end = std.math.add(u64, offset, len) catch return error.IntegerOverflow;
        if (limit) |size| if (end > size) return error.InvalidDstExtents;
        total = std.math.add(u64, total, len) catch return error.IntegerOverflow;
        if (count != 0 and previous_end == offset) {
            ranges[count - 1].num_blocks += blocks;
            ranges[count - 1].length_bytes += len;
        } else {
            ranges[count] = .{ .start_block = start, .num_blocks = blocks, .offset_bytes = offset, .length_bytes = len };
            count += 1;
        }
        previous_end = end;
    }
    return .{ .ranges = ranges[0..count], .bytes = total };
}

fn byOffset(_: void, a: Extent, b: Extent) bool {
    return a.offset_bytes < b.offset_bytes;
}

pub fn buildPlan(
    allocator: std.mem.Allocator,
    manifest: *const proto.DeltaArchiveManifest,
    data_offset: u64,
    selected: []const []const u8,
) Error!Plan {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const aa = arena.allocator();

    var jobs = std.array_list.Managed(PartitionJob).init(aa);
    const unit = manifest.block_size orelse extent_writer.block_size;
    if (unit == 0) return error.InvalidDstExtents;
    var names = std.StringHashMap(void).init(aa);

    for (manifest.partitions.items, 0..) |partition, partition_index| {
        const name_raw = partition.partition_name;
        try validatePartitionName(name_raw);
        if (selected.len != 0 and !containsPartition(selected, name_raw)) continue;
        if ((try names.getOrPut(name_raw)).found_existing) return error.InvalidPartitionName;
        if (partition.hash_tree_extent != null or partition.fec_extent != null) return error.UnhandledOperationType;

        const name = try aa.dupe(u8, name_raw);
        const op_count = partition.operations.items.len;
        var operations = try aa.alloc(Operation, op_count);

        const info = partition.new_partition_info orelse proto.PartitionInfo{};
        const old_size = if (partition.old_partition_info) |old| old.size else null;
        var destinations = std.array_list.Managed(Extent).init(allocator);
        defer destinations.deinit();

        for (partition.operations.items, 0..) |op, operation_index| {
            if (op.dst_extents.items.len == 0) return error.InvalidDstExtents;

            const blob_off_u64 = op.data_offset orelse 0;
            const blob_len_u64 = op.data_length orelse 0;
            const blob_abs = std.math.add(u64, data_offset, blob_off_u64) catch return error.IntegerOverflow;
            if (blob_len_u64 > std.math.maxInt(u64) - blob_abs) return error.IntegerOverflow;
            const op_type = op.type;

            const dst = try layout(aa, op.dst_extents.items, unit, info.size);
            const src = try layout(aa, op.src_extents.items, unit, old_size);
            if (op_type == .SOURCE_COPY and src.bytes != dst.bytes) return error.InvalidDstExtents;
            if (op_type == .SOURCE_BSDIFF and
                ((op.src_length orelse src.bytes) != src.bytes or (op.dst_length orelse dst.bytes) != dst.bytes))
                return error.InvalidDstExtents;
            try destinations.appendSlice(dst.ranges);

            const sha256: ?[]const u8 = if (op.data_sha256_hash) |s| try aa.dupe(u8, s) else null;
            const src_sha256: ?[]const u8 = if (op.src_sha256_hash) |s| try aa.dupe(u8, s) else null;

            operations[operation_index] = .{
                .op_type = op_type,
                .blob_offset = blob_abs,
                .blob_length = blob_len_u64,
                .expected_uncompressed = dst.bytes,
                .extents = dst.ranges,
                .src_extents = src.ranges,
                .src_length = src.bytes,
                .sha256 = sha256,
                .src_sha256 = src_sha256,
            };
        }

        // Sort a copy: each operation must consume bytes in its original extent order.
        std.mem.sort(Extent, destinations.items, {}, byOffset);
        var end: u64 = 0;
        for (destinations.items) |range| {
            if (range.offset_bytes < end) return error.InvalidDstExtents;
            end = range.offset_bytes + range.length_bytes;
        }
        try jobs.append(.{
            .pidx = partition_index,
            .name = name,
            .operations = operations,
            .total_output_bytes = info.size orelse end,
            .sha256 = if (info.hash) |hash| try aa.dupe(u8, hash) else null,
            .total_operations = op_count,
        });
    }

    return .{
        .arena = arena,
        .jobs = try jobs.toOwnedSlice(),
    };
}

fn containsPartition(parts: []const []const u8, name: []const u8) bool {
    for (parts) |part| {
        if (std.mem.eql(u8, part, name)) return true;
    }
    return false;
}

fn validatePartitionName(name: []const u8) Error!void {
    if (name.len == 0) return error.InvalidPartitionName;
    if (std.mem.indexOfScalar(u8, name, 0) != null) return error.InvalidPartitionName;
    if (std.fs.path.isAbsolute(name)) return error.InvalidPartitionName;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return error.InvalidPartitionName;
    if (std.mem.indexOfScalar(u8, name, '\\') != null) return error.InvalidPartitionName;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidPartitionName;
}

test "validatePartitionName accepts normal Android partition names" {
    try validatePartitionName("boot");
    try validatePartitionName("vendor_boot");
    try validatePartitionName("system_ext");
}

test "sparse ranges honor block size, declared size, overlap and duplicate names" {
    const a = std.testing.allocator;
    var ranges = [_]proto.Extent{
        .{ .start_block = 3, .num_blocks = 1 },
        .{ .start_block = 0, .num_blocks = 1 },
    };
    var ops = [_]proto.InstallOperation{.{ .type = .ZERO, .dst_extents = .fromOwnedSlice(&ranges) }};
    var parts: [2]proto.PartitionUpdate = @splat(.{ .partition_name = "boot", .operations = .fromOwnedSlice(&ops) });
    var m = proto.DeltaArchiveManifest{ .block_size = 512, .partitions = .fromOwnedSlice(parts[0..1]) };
    var sparse = try buildPlan(a, &m, 0, &.{});
    defer sparse.deinit();
    try std.testing.expectEqual(2048, sparse.jobs[0].total_output_bytes);
    try std.testing.expectEqual(1536, sparse.jobs[0].operations[0].extents[0].offset_bytes);
    parts[0].new_partition_info = .{ .size = 4096 };
    var padded = try buildPlan(a, &m, 0, &.{});
    defer padded.deinit();
    try std.testing.expectEqual(4096, padded.jobs[0].total_output_bytes);
    parts[0].new_partition_info = .{ .size = 1024 };
    try std.testing.expectError(error.InvalidDstExtents, buildPlan(a, &m, 0, &.{}));
    ranges[0].start_block = 0;
    try std.testing.expectError(error.InvalidDstExtents, buildPlan(a, &m, 0, &.{}));
    ranges[0].start_block = 1;
    m.partitions = .fromOwnedSlice(&parts);
    try std.testing.expectError(error.InvalidPartitionName, buildPlan(a, &m, 0, &.{}));
}

test "validatePartitionName rejects traversal and path separators" {
    try std.testing.expectError(error.InvalidPartitionName, validatePartitionName("../boot"));
    try std.testing.expectError(error.InvalidPartitionName, validatePartitionName("/boot"));
    try std.testing.expectError(error.InvalidPartitionName, validatePartitionName("vendor/boot"));
    try std.testing.expectError(error.InvalidPartitionName, validatePartitionName("vendor\\boot"));
    try std.testing.expectError(error.InvalidPartitionName, validatePartitionName(".."));
}
