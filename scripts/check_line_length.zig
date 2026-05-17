//! TigerStyle 100-column lint.
//!
//! Walks one or more directory roots and reports every line longer than
//! the configured maximum in any `*.zig` file. Exits non-zero on the
//! first offending file so CI fails loudly.
//!
//! Run via `zig build lint` (or as part of `zig build test`). Pass
//! roots as CLI args; defaults to `src/` when invoked with no args.
//!
//! Why this exists: `zig fmt` will happily emit lines beyond 100 cols
//! if the input has them, and the TigerStyle cap is a hard limit, not
//! a soft preference. Catching this in CI prevents drift.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;

const max_line_columns: usize = 100;

/// Roots we always skip. Vendored upstream files (e.g. the patched TLS
/// client tracked against stdlib) are deliberately excluded — we don't
/// own their column policy and rewrapping defeats easy upstream diffs.
const skip_path_components = [_][]const u8{
    "tls",
};

const Stats = struct {
    files_scanned: usize = 0,
    files_with_violations: usize = 0,
    violations: usize = 0,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena_alloc = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena_alloc);
    assert(args.len >= 1);
    const roots = if (args.len > 1) args[1..] else &[_][]const u8{"src"};
    assert(roots.len > 0);

    var stats: Stats = .{};
    var stderr_buf: [4096]u8 = undefined;
    var stderr_writer = Io.File.stderr().writerStreaming(io, &stderr_buf);
    const stderr = &stderr_writer.interface;

    for (roots) |root| {
        try scan_root(io, gpa, root, stderr, &stats);
    }
    try stderr.flush();

    assert(stats.violations <= stats.files_with_violations * 100_000);
    if (stats.violations == 0) {
        try stdout_print(io, "line-length OK: {d} files, all lines <= {d} cols\n", .{
            stats.files_scanned,
            max_line_columns,
        });
        return;
    }
    try stdout_print(io, "line-length FAIL: {d} violations across {d}/{d} files (>{d} cols)\n", .{
        stats.violations,
        stats.files_with_violations,
        stats.files_scanned,
        max_line_columns,
    });
    std.process.exit(1);
}

fn scan_root(
    io: Io,
    gpa: std.mem.Allocator,
    root: []const u8,
    stderr: *Io.Writer,
    stats: *Stats,
) !void {
    assert(root.len > 0);
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            try stderr.print("warning: root not found: {s}\n", .{root});
            return;
        },
        else => return err,
    };
    defer dir.close(io);

    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!is_zig_file(entry.basename)) continue;
        if (path_is_skipped(entry.path)) continue;
        try scan_one(io, gpa, entry.dir, entry.basename, entry.path, root, stderr, stats);
    }
}

fn scan_one(
    io: Io,
    gpa: std.mem.Allocator,
    dir: Io.Dir,
    basename: []const u8,
    rel_path: []const u8,
    root: []const u8,
    stderr: *Io.Writer,
    stats: *Stats,
) !void {
    assert(basename.len > 0);
    assert(rel_path.len > 0);
    const bytes = try dir.readFileAlloc(io, basename, gpa, .limited(8 * 1024 * 1024));
    defer gpa.free(bytes);
    stats.files_scanned += 1;

    var line_no: usize = 1;
    var line_start: usize = 0;
    var file_offenses: usize = 0;
    for (bytes, 0..) |byte, i| {
        if (byte != '\n') continue;
        const line = bytes[line_start..i];
        const cols = visible_columns(line);
        if (cols > max_line_columns) {
            try stderr.print("{s}/{s}:{d}  {d} cols > {d}\n", .{
                root,
                rel_path,
                line_no,
                cols,
                max_line_columns,
            });
            file_offenses += 1;
            stats.violations += 1;
        }
        line_no += 1;
        line_start = i + 1;
    }
    if (file_offenses > 0) stats.files_with_violations += 1;
    assert(file_offenses <= stats.violations);
}

/// Count visible columns. ASCII is one column per byte; any byte >= 0x80
/// belongs to a UTF-8 continuation or lead byte. We count only the lead
/// byte (high bits 0xxxxxxx or 11xxxxxx) so a `é` counts as one column
/// rather than two. Carriage returns are stripped.
fn visible_columns(line: []const u8) usize {
    var cols: usize = 0;
    for (line) |b| {
        if (b == '\r') continue;
        if ((b & 0xC0) == 0x80) continue; // UTF-8 continuation byte
        cols += 1;
    }
    return cols;
}

fn is_zig_file(name: []const u8) bool {
    if (name.len < 5) return false;
    return std.mem.endsWith(u8, name, ".zig");
}

/// Skip any path that contains a component matching `skip_path_components`.
/// We match on a path segment so substrings like `notatls.zig` are not
/// false-positives.
fn path_is_skipped(path: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |segment| {
        for (skip_path_components) |skip| {
            if (std.mem.eql(u8, segment, skip)) return true;
        }
    }
    return false;
}

fn stdout_print(io: Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [1024]u8 = undefined;
    var w = Io.File.stdout().writerStreaming(io, &buf);
    try w.interface.print(fmt, args);
    try w.interface.flush();
}

test "visible_columns counts ASCII one per byte" {
    try std.testing.expectEqual(@as(usize, 5), visible_columns("hello"));
    try std.testing.expectEqual(@as(usize, 0), visible_columns(""));
}

test "visible_columns ignores UTF-8 continuation bytes" {
    // `é` is 0xC3 0xA9 → 1 lead byte + 1 continuation byte = 1 column.
    try std.testing.expectEqual(@as(usize, 1), visible_columns("é"));
    try std.testing.expectEqual(@as(usize, 3), visible_columns("éé "));
}

test "visible_columns strips trailing CR" {
    try std.testing.expectEqual(@as(usize, 5), visible_columns("hello\r"));
}

test "is_zig_file matches .zig and rejects others" {
    try std.testing.expect(is_zig_file("foo.zig"));
    try std.testing.expect(is_zig_file("a.zig"));
    try std.testing.expect(!is_zig_file("foo.zigx"));
    try std.testing.expect(!is_zig_file("foo.md"));
    try std.testing.expect(!is_zig_file(""));
}

test "path_is_skipped matches segments, not substrings" {
    try std.testing.expect(path_is_skipped("tls/Client.zig"));
    try std.testing.expect(path_is_skipped("sol/tls/foo.zig"));
    try std.testing.expect(!path_is_skipped("notatls/foo.zig"));
    try std.testing.expect(!path_is_skipped("tls_helpers.zig"));
}
