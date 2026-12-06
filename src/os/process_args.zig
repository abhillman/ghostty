//! Read the argument vector (argv) of another process by pid.
//!
//! This is supported on macOS (via the `KERN_PROCARGS2` sysctl) and
//! Linux (via `/proc/<pid>/cmdline`). On other platforms it always
//! returns null.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const global = @import("../global.zig");

const log = std.log.scoped(.process_args);

/// The largest argument buffer we're willing to read. This is far larger
/// than any realistic command line we care about (e.g. an ssh invocation).
const max_len = 256 * 1024;

/// Returns the argv of the process with the given pid, or null if it
/// can't be determined (the process doesn't exist, we don't have
/// permission, the platform isn't supported, etc.).
///
/// The returned slice and every string in it are allocated with `alloc`.
/// The easiest way to free everything is to use an arena.
pub fn argv(alloc: Allocator, pid: u64) Allocator.Error!?[]const []const u8 {
    return switch (comptime builtin.target.os.tag) {
        .macos => try argvDarwin(alloc, pid),
        .linux => try argvLinux(alloc, pid),
        else => null,
    };
}

fn argvDarwin(alloc: Allocator, pid: u64) Allocator.Error!?[]const []const u8 {
    // These values are from <sys/sysctl.h>.
    const CTL_KERN: c_int = 1;
    const KERN_ARGMAX: c_int = 8;
    const KERN_PROCARGS2: c_int = 49;

    const pid_int = std.math.cast(c_int, pid) orelse return null;

    // Find the maximum size of the arguments buffer.
    var argmax: c_int = 0;
    var argmax_len: usize = @sizeOf(c_int);
    {
        var mib = [_]c_int{ CTL_KERN, KERN_ARGMAX };
        if (std.c.sysctl(&mib, mib.len, &argmax, &argmax_len, null, 0) != 0) return null;
    }
    const buf_len: usize = @min(max_len, std.math.cast(usize, argmax) orelse return null);
    if (buf_len == 0) return null;

    const buf = try alloc.alloc(u8, buf_len);
    defer alloc.free(buf);

    var len: usize = buf.len;
    {
        var mib = [_]c_int{ CTL_KERN, KERN_PROCARGS2, pid_int };
        if (std.c.sysctl(&mib, mib.len, buf.ptr, &len, null, 0) != 0) {
            log.debug("sysctl KERN_PROCARGS2 failed for pid={}", .{pid});
            return null;
        }
    }

    return try parseProcArgs2(alloc, buf[0..len]);
}

/// Parse the buffer returned by the macOS `KERN_PROCARGS2` sysctl. Its
/// layout is: argc (a native c_int), the executable path (null-terminated),
/// some padding null bytes, then `argc` null-terminated arguments followed
/// by the environment (which we ignore).
fn parseProcArgs2(alloc: Allocator, data: []const u8) Allocator.Error!?[]const []const u8 {
    if (data.len < @sizeOf(c_int)) return null;
    const argc_raw = std.mem.readInt(c_int, data[0..@sizeOf(c_int)], builtin.cpu.arch.endian());
    const argc = std.math.cast(usize, argc_raw) orelse return null;
    if (argc == 0) return null;

    var pos: usize = @sizeOf(c_int);

    // Skip the executable path.
    pos = (std.mem.indexOfScalarPos(u8, data, pos, 0) orelse return null);

    // Skip the padding.
    while (pos < data.len and data[pos] == 0) pos += 1;

    // We free on both errors and on returning null (truncated data),
    // so we can't use errdefer here.
    var result: std.ArrayList([]const u8) = .empty;
    var success = false;
    defer if (!success) {
        for (result.items) |arg| alloc.free(arg);
        result.deinit(alloc);
    };

    while (result.items.len < argc) {
        if (pos >= data.len) return null;
        const end = std.mem.indexOfScalarPos(u8, data, pos, 0) orelse return null;
        const arg = try alloc.dupe(u8, data[pos..end]);
        result.append(alloc, arg) catch |err| {
            alloc.free(arg);
            return err;
        };
        pos = end + 1;
    }

    const owned = try result.toOwnedSlice(alloc);
    success = true;
    return owned;
}

fn argvLinux(alloc: Allocator, pid: u64) Allocator.Error!?[]const []const u8 {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/cmdline", .{pid}) catch return null;

    var file = std.Io.Dir.openFileAbsolute(global.io(), path, .{}) catch return null;
    defer file.close(global.io());

    const buf = try alloc.alloc(u8, max_len);
    defer alloc.free(buf);
    const len = file.readPositionalAll(global.io(), buf, 0) catch return null;

    // If we filled the whole buffer the command line may be truncated,
    // in which case it is not safe to use.
    if (len == 0 or len == buf.len) return null;

    return try parseNullSeparated(alloc, buf[0..len]);
}

/// Parse a list of null-terminated strings, as in `/proc/<pid>/cmdline`.
fn parseNullSeparated(alloc: Allocator, data: []const u8) Allocator.Error!?[]const []const u8 {
    // The final argument is null-terminated, so trim that terminator
    // before splitting so we don't produce a trailing empty argument.
    const trimmed = if (data.len > 0 and data[data.len - 1] == 0)
        data[0 .. data.len - 1]
    else
        data;
    if (trimmed.len == 0) return null;

    var result: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (result.items) |arg| alloc.free(arg);
        result.deinit(alloc);
    }

    var it = std.mem.splitScalar(u8, trimmed, 0);
    while (it.next()) |arg_raw| {
        const arg = try alloc.dupe(u8, arg_raw);
        result.append(alloc, arg) catch |err| {
            alloc.free(arg);
            return err;
        };
    }

    return try result.toOwnedSlice(alloc);
}

fn freeArgv(alloc: Allocator, args: []const []const u8) void {
    for (args) |arg| alloc.free(arg);
    alloc.free(args);
}

test "parseProcArgs2" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(alloc);
    var argc_bytes: [@sizeOf(c_int)]u8 = undefined;
    std.mem.writeInt(c_int, &argc_bytes, 3, builtin.cpu.arch.endian());
    try data.appendSlice(alloc, &argc_bytes);
    try data.appendSlice(alloc, "/usr/bin/ssh\x00\x00\x00\x00");
    try data.appendSlice(alloc, "ssh\x00-p\x002222\x00");
    try data.appendSlice(alloc, "HOME=/Users/me\x00PATH=/usr/bin\x00");

    const args = (try parseProcArgs2(alloc, data.items)).?;
    defer freeArgv(alloc, args);
    try testing.expectEqual(@as(usize, 3), args.len);
    try testing.expectEqualStrings("ssh", args[0]);
    try testing.expectEqualStrings("-p", args[1]);
    try testing.expectEqualStrings("2222", args[2]);
}

test "parseProcArgs2 truncated" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(alloc);
    var argc_bytes: [@sizeOf(c_int)]u8 = undefined;
    std.mem.writeInt(c_int, &argc_bytes, 3, builtin.cpu.arch.endian());
    try data.appendSlice(alloc, &argc_bytes);
    try data.appendSlice(alloc, "/usr/bin/ssh\x00ssh\x00-p");

    try testing.expect((try parseProcArgs2(alloc, data.items)) == null);
}

test "parseNullSeparated" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const args = (try parseNullSeparated(alloc, "ssh\x00-t\x00host\x00")).?;
    defer freeArgv(alloc, args);
    try testing.expectEqual(@as(usize, 3), args.len);
    try testing.expectEqualStrings("ssh", args[0]);
    try testing.expectEqualStrings("-t", args[1]);
    try testing.expectEqualStrings("host", args[2]);

    // Empty arguments in the middle are preserved.
    const args2 = (try parseNullSeparated(alloc, "a\x00\x00b\x00")).?;
    defer freeArgv(alloc, args2);
    try testing.expectEqual(@as(usize, 3), args2.len);
    try testing.expectEqualStrings("", args2[1]);

    try testing.expect((try parseNullSeparated(alloc, "")) == null);
}

test "argv of current process" {
    switch (comptime builtin.target.os.tag) {
        .macos, .linux => {},
        else => return error.SkipZigTest,
    }

    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const pid: u64 = @intCast(std.c.getpid());
    const args = (try argv(arena.allocator(), pid)).?;
    try testing.expect(args.len > 0);
    try testing.expect(args[0].len > 0);
}
