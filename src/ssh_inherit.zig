//! Support for the `inherit-ssh-session` config: when a new surface is
//! created from a surface whose foreground process is an interactive
//! `ssh` session, build a command that opens a new session to the same
//! destination in the same remote working directory.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// ssh options that take an argument, from ssh(1). When one of these
/// appears in a combined flag group (e.g. `-vp2222` or `-p 2222`), the
/// rest of the group, or the next argument, is its value.
const options_with_arg = "BbcDEeFIiJLlmOoPpQRSWw";

/// ssh options that mean this is not an interactive session we can
/// sensibly replicate: no remote command (`-N`), stdio forwarding (`-W`),
/// background (`-f`), control commands (`-O`), printing config (`-G`),
/// queries (`-Q`), version (`-V`), subsystems (`-s`), or no tty (`-T`).
const disqualifying_options = "NWfOGQVsT";

/// Returns true if `argv` is an interactive ssh session: the program is
/// `ssh`, there is a destination, there is no remote command, and no
/// option that makes the session non-interactive.
pub fn isInteractiveSsh(argv: []const []const u8) bool {
    return destinationIndex(argv) != null;
}

/// Returns the index of the destination argument in `argv` if this is an
/// interactive ssh session (see `isInteractiveSsh`), or null.
fn destinationIndex(argv: []const []const u8) ?usize {
    if (argv.len < 2) return null;
    if (!std.mem.eql(u8, std.fs.path.basename(argv[0]), "ssh")) return null;

    var destination: ?usize = null;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];

        // "--" ends options. The next argument is the destination (if we
        // don't have one yet) and anything after that is a command.
        if (std.mem.eql(u8, arg, "--")) {
            const rest = argv[i + 1 ..];
            if (destination == null) {
                if (rest.len != 1) return null;
                return i + 1;
            }
            return if (rest.len == 0) destination else null;
        }

        // A non-option argument: the first is the destination and any
        // other is the start of a remote command.
        if (arg.len < 2 or arg[0] != '-') {
            if (destination != null) return null;
            destination = i;
            continue;
        }

        // An option group, such as "-v", "-tt", "-p2222" or "-vp 2222".
        // OpenSSH allows options after the destination too.
        var j: usize = 1;
        while (j < arg.len) : (j += 1) {
            const c = arg[j];
            if (std.mem.indexOfScalar(u8, disqualifying_options, c) != null) return null;
            if (std.mem.indexOfScalar(u8, options_with_arg, c) != null) {
                // The value is the rest of this arg or the next arg.
                if (j + 1 == arg.len) {
                    i += 1;
                    if (i >= argv.len) return null;
                }
                break;
            }
        }
    }

    return destination;
}

/// Build a shell command (to be run with `/bin/sh -c`) that starts a new
/// interactive ssh session using the same arguments as `argv`, and, if
/// `remote_pwd` is given, changes to that directory on the remote host.
///
/// Returns null if `argv` is not an interactive ssh session.
pub fn command(
    alloc: Allocator,
    argv: []const []const u8,
    remote_pwd: ?[]const u8,
) Allocator.Error!?[:0]const u8 {
    if (destinationIndex(argv) == null) return null;

    var buf: Writer.Allocating = .init(alloc);
    defer buf.deinit();
    const w = &buf.writer;

    writeCommand(alloc, w, argv, remote_pwd) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.OutOfMemory => return error.OutOfMemory,
    };

    return try buf.toOwnedSliceSentinel(0);
}

fn writeCommand(
    alloc: Allocator,
    w: *Writer,
    argv: []const []const u8,
    remote_pwd: ?[]const u8,
) (Allocator.Error || Writer.Error)!void {
    try writeQuoted(w, argv[0]);

    const pwd = remote_pwd orelse "";
    if (pwd.len > 0) {
        // We're adding a remote command, which disables the tty that
        // ssh would otherwise allocate for an interactive session, so
        // force it back on.
        try w.writeAll(" -t");
    }

    for (argv[1..]) |arg| {
        try w.writeByte(' ');
        try writeQuoted(w, arg);
    }

    if (pwd.len > 0) {
        // The remote command is interpreted by the remote user's shell.
        // We change directory (ignoring failure, e.g. if it no longer
        // exists) and then replace it with an interactive login shell.
        var remote: Writer.Allocating = .init(alloc);
        defer remote.deinit();
        try remote.writer.writeAll("cd -- ");
        try writeQuoted(&remote.writer, pwd);
        try remote.writer.writeAll(" 2>/dev/null; exec \"$SHELL\" -l");

        try w.writeByte(' ');
        try writeQuoted(w, remote.written());
    }
}

/// Write `value` quoted for a POSIX shell. Values made only of characters
/// that are never special to the shell are written as is.
fn writeQuoted(w: *Writer, value: []const u8) Writer.Error!void {
    const safe = value.len > 0 and for (value) |c| {
        switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.', '/', ':', '@', '%', '+', '=', ',' => {},
            else => break false,
        }
    } else true;

    if (safe) {
        try w.writeAll(value);
        return;
    }

    try w.writeByte('\'');
    for (value) |c| {
        if (c == '\'') {
            try w.writeAll("'\\''");
        } else {
            try w.writeByte(c);
        }
    }
    try w.writeByte('\'');
}

test "isInteractiveSsh" {
    const testing = std.testing;
    const yes = [_][]const []const u8{
        &.{ "ssh", "host" },
        &.{ "/usr/bin/ssh", "user@host" },
        &.{ "ssh", "-p", "2222", "host" },
        &.{ "ssh", "-p2222", "host" },
        &.{ "ssh", "-vp", "2222", "host" },
        &.{ "ssh", "-J", "bastion", "-i", "~/.ssh/key", "host" },
        &.{ "ssh", "-o", "ForwardAgent=yes", "host" },
        &.{ "ssh", "-tt", "host" },
        &.{ "ssh", "host", "-v" },
        &.{ "ssh", "host", "-p", "22" },
        &.{ "ssh", "--", "host" },
        &.{ "ssh", "-v", "host", "--" },
        &.{ "ssh", "-L", "8080:localhost:80", "host" },
    };
    for (yes) |argv| try testing.expect(isInteractiveSsh(argv));

    const no = [_][]const []const u8{
        &.{"ssh"},
        &.{ "ssh", "-v" },
        &.{ "ssh", "-p", "2222" },
        &.{ "zsh", "host" },
        &.{ "sshd", "host" },
        &.{ "mosh", "host" },
        &.{ "ssh", "host", "htop" },
        &.{ "ssh", "host", "-v", "ls", "-la" },
        &.{ "ssh", "-N", "-L", "8080:localhost:80", "host" },
        &.{ "ssh", "-fN", "host" },
        &.{ "ssh", "-W", "target:22", "bastion" },
        &.{ "ssh", "-O", "check", "host" },
        &.{ "ssh", "-G", "host" },
        &.{ "ssh", "-T", "host" },
        &.{ "ssh", "-s", "host", "sftp" },
        &.{ "ssh", "--", "host", "ls" },
        &.{ "ssh", "host", "--", "ls" },
        &.{ "ssh", "host", "-p" },
    };
    for (no) |argv| try testing.expect(!isInteractiveSsh(argv));
}

test "command without remote pwd" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const cmd = (try command(alloc, &.{ "ssh", "-p", "2222", "user@host" }, null)).?;
    defer alloc.free(cmd);
    try testing.expectEqualStrings("ssh -p 2222 user@host", cmd);
}

test "command with remote pwd" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const cmd = (try command(alloc, &.{ "ssh", "host" }, "/home/me/src")).?;
    defer alloc.free(cmd);
    try testing.expectEqualStrings(
        "ssh -t host 'cd -- /home/me/src 2>/dev/null; exec \"$SHELL\" -l'",
        cmd,
    );
}

test "command quotes awkward arguments and paths" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const cmd = (try command(
        alloc,
        &.{ "ssh", "-o", "ProxyCommand=nc %h %p", "host" },
        "/tmp/it's here",
    )).?;
    defer alloc.free(cmd);
    try testing.expectEqualStrings(
        "ssh -t -o 'ProxyCommand=nc %h %p' host " ++
            "'cd -- '\\''/tmp/it'\\''\\'\\'''\\''s here'\\'' 2>/dev/null; exec \"$SHELL\" -l'",
        cmd,
    );
}

test "command rejects non-interactive ssh" {
    const testing = std.testing;
    try testing.expect((try command(testing.allocator, &.{ "ssh", "host", "ls" }, "/tmp")) == null);
    try testing.expect((try command(testing.allocator, &.{ "bash", "-l" }, "/tmp")) == null);
}
