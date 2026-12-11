pub const cli = @import("cli/root.zig");
pub const payload = @import("payload/root.zig");
pub const input = @import("input/root.zig");
pub const utils = @import("utils/root.zig");
pub const fs_hash = @import("utils/fs_hash.zig");
pub const fixtures = @import("utils/fixture_constants.zig");

test {
    _ = @import("errors.zig");
    _ = @import("cli/help.zig");
    _ = @import("cli/messages.zig");
    _ = @import("cli/output.zig");
    _ = @import("cli/parse.zig");
    _ = @import("cli/render.zig");
    _ = @import("cli/runner.zig");
    _ = @import("cli/style.zig");
    _ = @import("cli/types.zig");
    _ = @import("cli/ui.zig");
    _ = @import("compress/root.zig");
    _ = @import("compress/bzip2/root.zig");
    _ = @import("input/archive_common.zig");
    _ = @import("input/payload_tar.zig");
    _ = @import("input/payload_zip.zig");
    _ = @import("payload/bsdiff.zig");
    _ = @import("payload/engine.zig");
    _ = @import("payload/memory_budget.zig");
    _ = @import("payload/operation.zig");
    _ = @import("payload/extent_writer.zig");
    _ = @import("payload/extract_plan.zig");
    _ = @import("payload/header.zig");
    _ = @import("payload/progress.zig");
    _ = @import("payload/root.zig");
    _ = @import("utils/fs_hash.zig");
    _ = @import("utils/platform.zig");
    _ = @import("utils/render_style.zig");
}
