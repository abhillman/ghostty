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

/// The remote command we generate is `cd -- <path> <suffix>`. We
/// recognize it in a session's argv so that a session that was itself
/// inherited can be inherited again.
const remote_command_prefix = "cd -- ";
const remote_command_suffix = " 2>/dev/null; exec \"$SHELL\" -l";

/// Returns true if `argv` is an interactive ssh session: the program is
/// `ssh`, there is a destination, there is no remote command (other than
/// one we generated, see `command`), and no option that makes the session
/// non-interactive.
pub fn isInteractiveSsh(argv: []const []const u8) bool {
    return parse(argv) != null;
}

const Parsed = struct {
    /// Index of the destination argument.
    destination: usize,

    /// Index of the remote command we generated for a previously
    /// inherited session, if this is one.
    inherited_command: ?usize = null,
};

/// Returns the program to run for `argv0`. A leading "-" marks a login
/// process (e.g. bash's `exec -l`, which Ghostty uses to start commands on
/// macOS, turns "ssh" into "-ssh"), and is not part of the program name.
fn program(argv0: []const u8) []const u8 {
    return if (argv0.len > 1 and argv0[0] == '-') argv0[1..] else argv0;
}

/// Parse `argv` if this is an interactive ssh session (see
/// `isInteractiveSsh`), or return null.
fn parse(argv: []const []const u8) ?Parsed {
    if (argv.len < 2) return null;
    if (!std.mem.eql(u8, std.fs.path.basename(program(argv[0])), "ssh")) return null;

    var destination: ?usize = null;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];

        // "--" ends options. The next argument is the destination (if we
        // don't have one yet) and anything after that is a command.
        if (std.mem.eql(u8, arg, "--")) {
            var rest_start = i + 1;
            if (destination == null) {
                if (rest_start >= argv.len) return null;
                destination = rest_start;
                rest_start += 1;
            }
            return finish(destination.?, argv[rest_start..], rest_start);
        }

        // A non-option argument: the first is the destination and any
        // other is the start of a remote command.
        if (arg.len < 2 or arg[0] != '-') {
            if (destination) |d| return finish(d, argv[i..], i);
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

    return .{ .destination = destination orelse return null };
}

/// Finish parsing given the remote command (`rest`, starting at index
/// `rest_start` in argv). The only remote command we accept is one we
/// generated ourselves.
fn finish(
    destination: usize,
    rest: []const []const u8,
    rest_start: usize,
) ?Parsed {
    if (rest.len == 0) return .{ .destination = destination };
    if (rest.len == 1 and isInheritedRemoteCommand(rest[0])) return .{
        .destination = destination,
        .inherited_command = rest_start,
    };
    return null;
}

fn isInheritedRemoteCommand(arg: []const u8) bool {
    return arg.len > remote_command_prefix.len + remote_command_suffix.len and
        std.mem.startsWith(u8, arg, remote_command_prefix) and
        std.mem.endsWith(u8, arg, remote_command_suffix);
}

/// Build a shell command (to be run with `/bin/sh -c`) that starts a new
/// interactive ssh session using the same arguments as `argv`, and, if
/// `remote_pwd` is given, changes to that directory on the remote host.
///
/// If `argv` is itself a session we built, the remote command we added
/// is replaced. If no `remote_pwd` is given, it is reused so the new
/// session starts in the same directory the previous one did.
///
/// Returns null if `argv` is not an interactive ssh session.
pub fn command(
    alloc: Allocator,
    argv: []const []const u8,
    remote_pwd: ?[]const u8,
) Allocator.Error!?[:0]const u8 {
    const parsed = parse(argv) orelse return null;

    var buf: Writer.Allocating = .init(alloc);
    defer buf.deinit();
    const w = &buf.writer;

    writeCommand(alloc, w, argv, parsed, remote_pwd) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.OutOfMemory => return error.OutOfMemory,
    };

    return try buf.toOwnedSliceSentinel(0);
}

fn writeCommand(
    alloc: Allocator,
    w: *Writer,
    argv: []const []const u8,
    parsed: Parsed,
    remote_pwd: ?[]const u8,
) (Allocator.Error || Writer.Error)!void {
    try writeQuoted(w, program(argv[0]));

    const pwd = remote_pwd orelse "";
    const previous: ?[]const u8 = if (parsed.inherited_command) |idx| argv[idx] else null;
    const has_remote_command = pwd.len > 0 or previous != null;
    if (has_remote_command) {
        // We're adding a remote command, which disables the tty that
        // ssh would otherwise allocate for an interactive session, so
        // force it back on.
        try w.writeAll(" -t");
    }

    for (argv[1..], 1..) |arg, idx| {
        // Drop the remote command and the "-t" (always directly after
        // argv[0]) that we added for a previously inherited session.
        if (parsed.inherited_command) |cmd_idx| {
            if (idx == cmd_idx) continue;
            if (idx == 1 and std.mem.eql(u8, arg, "-t")) continue;
        }

        try w.writeByte(' ');
        try writeQuoted(w, arg);
    }

    if (pwd.len > 0) {
        // The remote command is interpreted by the remote user's shell.
        // We change directory (ignoring failure, e.g. if it no longer
        // exists) and then replace it with an interactive login shell.
        var remote: Writer.Allocating = .init(alloc);
        defer remote.deinit();
        try remote.writer.writeAll(remote_command_prefix);
        try writeQuoted(&remote.writer, pwd);
        try remote.writer.writeAll(remote_command_suffix);

        try w.writeByte(' ');
        try writeQuoted(w, remote.written());
    } else if (previous) |v| {
        try w.writeByte(' ');
        try writeQuoted(w, v);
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

test "inherited session can be inherited again" {
    const testing = std.testing;
    const alloc = testing.allocator;

    // The argv of a session we built for "ssh -p 2222 host" in /tmp.
    const first = (try command(alloc, &.{ "ssh", "-p", "2222", "host" }, "/tmp")).?;
    defer alloc.free(first);
    const inherited_argv = [_][]const u8{
        "ssh",
        "-t",
        "-p",
        "2222",
        "host",
        "cd -- /tmp 2>/dev/null; exec \"$SHELL\" -l",
    };
    try testing.expect(isInteractiveSsh(&inherited_argv));

    // With a newer remote pwd, we replace our command and don't
    // accumulate "-t" flags.
    {
        const cmd = (try command(alloc, &inherited_argv, "/var/log")).?;
        defer alloc.free(cmd);
        try testing.expectEqualStrings(
            "ssh -t -p 2222 host 'cd -- /var/log 2>/dev/null; exec \"$SHELL\" -l'",
            cmd,
        );
    }

    // Without one, we reuse the previous directory, giving the same
    // command we built the first time.
    {
        const cmd = (try command(alloc, &inherited_argv, null)).?;
        defer alloc.free(cmd);
        try testing.expectEqualStrings(first, cmd);
    }

    // Also after "--".
    {
        const argv = [_][]const u8{ "ssh", "-t", "--", "host", "cd -- /tmp 2>/dev/null; exec \"$SHELL\" -l" };
        const cmd = (try command(alloc, &argv, null)).?;
        defer alloc.free(cmd);
        try testing.expectEqualStrings(
            "ssh -t -- host 'cd -- /tmp 2>/dev/null; exec \"$SHELL\" -l'",
            cmd,
        );
    }

    // Commands that only look similar are still rejected.
    try testing.expect(!isInteractiveSsh(&.{ "ssh", "host", "cd -- /tmp; rm -rf x" }));
    try testing.expect(!isInteractiveSsh(&.{ "ssh", "host", "cd -- /tmp 2>/dev/null; exec \"$SHELL\" -l", "extra" }));
}

test "login-style argv0" {
    const testing = std.testing;
    const alloc = testing.allocator;

    // On macOS, Ghostty runs commands via bash's `exec -l`, so an
    // inherited session's ssh has argv[0] "-ssh".
    const argv = [_][]const u8{
        "-ssh",
        "-t",
        "host",
        "cd -- /tmp 2>/dev/null; exec \"$SHELL\" -l",
    };
    try testing.expect(isInteractiveSsh(&argv));

    const cmd = (try command(alloc, &argv, "/var/log")).?;
    defer alloc.free(cmd);
    try testing.expectEqualStrings(
        "ssh -t host 'cd -- /var/log 2>/dev/null; exec \"$SHELL\" -l'",
        cmd,
    );

    try testing.expect(isInteractiveSsh(&.{ "-/usr/bin/ssh", "host" }));
    try testing.expect(!isInteractiveSsh(&.{ "-", "host" }));
    try testing.expect(!isInteractiveSsh(&.{ "-sshd", "host" }));
}

test "command rejects non-interactive ssh" {
    const testing = std.testing;
    try testing.expect((try command(testing.allocator, &.{ "ssh", "host", "ls" }, "/tmp")) == null);
    try testing.expect((try command(testing.allocator, &.{ "bash", "-l" }, "/tmp")) == null);
}
