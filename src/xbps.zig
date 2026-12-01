const std = @import("std");

pub const version = "2.0.1";

const Escalator = enum { sudo, doas, su };

fn printOut(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(io, &buffer);
    try writer.interface.print(fmt, args);
    try writer.interface.flush();
}

fn printErr(io: std.Io, comptime fmt: []const u8, args: anytype) !void {
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.File.stderr().writerStreaming(io, &buffer);
    try writer.interface.print(fmt, args);
    try writer.interface.flush();
}

fn runCommand(io: std.Io, argv: []const []const u8) !u8 {
    var child = try std.process.spawn(io, .{ .argv = argv });
    const term = try child.wait(io);
    return switch (term) {
        .exited => |code| code,
        else => 1,
    };
}

fn hasExecutable(io: std.Io, alloc: std.mem.Allocator, path: []const u8, name: []const u8) bool {
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        if (dir.len == 0) continue;
        const full = std.fs.path.join(alloc, &.{ dir, name }) catch continue;
        defer alloc.free(full);
        std.Io.Dir.accessAbsolute(io, full, .{}) catch continue;
        return true;
    }
    return false;
}

fn detectEscalator(io: std.Io, alloc: std.mem.Allocator, path: []const u8) Escalator {
    if (hasExecutable(io, alloc, path, "sudo")) return .sudo;
    if (hasExecutable(io, alloc, path, "doas")) return .doas;
    return .su;
}

fn buildShellCommand(alloc: std.mem.Allocator, argv: []const []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(alloc);
    for (argv, 0..) |arg, index| {
        if (index != 0) try buf.append(alloc, ' ');
        try buf.append(alloc, '\'');
        for (arg) |char| {
            if (char == '\'') {
                try buf.appendSlice(alloc, "'\\''");
            } else {
                try buf.append(alloc, char);
            }
        }
        try buf.append(alloc, '\'');
    }
    return buf.toOwnedSlice(alloc);
}

fn runPrivileged(io: std.Io, alloc: std.mem.Allocator, path: []const u8, command: []const []const u8) !u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);

    switch (detectEscalator(io, alloc, path)) {
        .sudo => {
            try argv.append(alloc, "sudo");
            try argv.appendSlice(alloc, command);
        },
        .doas => {
            try argv.append(alloc, "doas");
            try argv.appendSlice(alloc, command);
        },
        .su => {
            const shell_command = try buildShellCommand(alloc, command);
            defer alloc.free(shell_command);
            try argv.append(alloc, "su");
            try argv.append(alloc, "-c");
            try argv.append(alloc, shell_command);
            return runCommand(io, argv.items);
        },
    }

    return runCommand(io, argv.items);
}

fn containsStr(list: []const []const u8, target: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, target)) return true;
    }
    return false;
}

fn extractPackageName(filename: []const u8) []const u8 {
    const stem = if (std.mem.endsWith(u8, filename, ".xbps"))
        filename[0 .. filename.len - ".xbps".len]
    else
        filename;

    const dot_idx = std.mem.lastIndexOfScalar(u8, stem, '.') orelse return stem;
    const without_arch = stem[0..dot_idx];
    const dash_idx = std.mem.lastIndexOfScalar(u8, without_arch, '-') orelse return stem;
    const ver_rev = without_arch[dash_idx + 1 ..];
    if (std.mem.indexOfScalar(u8, ver_rev, '_') != null and dash_idx > 0) {
        return without_arch[0..dash_idx];
    }
    return stem;
}

fn indexLocalDir(io: std.Io, dir: []const u8) !u8 {
    const script = "set -- \"$1\"/*.xbps; [ -e \"$1\" ] || { echo \"No .xbps files found in $2\" >&2; exit 1; }; exec xbps-rindex -a \"$@\"";
    const argv = &[_][]const u8{ "sh", "-c", script, "_", dir, dir };
    return runCommand(io, argv);
}

fn installLocal(io: std.Io, alloc: std.mem.Allocator, path: []const u8, args: []const []const u8) !u8 {
    var flags: std.ArrayList([]const u8) = .empty;
    defer flags.deinit(alloc);

    var pos_args: std.ArrayList([]const u8) = .empty;
    defer pos_args.deinit(alloc);

    var has_xbps_files = false;
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "-")) {
            try flags.append(alloc, arg);
        } else {
            if (std.mem.endsWith(u8, arg, ".xbps")) has_xbps_files = true;
            try pos_args.append(alloc, arg);
        }
    }

    if (pos_args.items.len == 0) {
        try printErr(io, "Usage: kyo install --local <file.xbps... | dir package...>\n", .{});
        return 1;
    }

    var repo_dirs: std.ArrayList([]const u8) = .empty;
    defer repo_dirs.deinit(alloc);

    var packages: std.ArrayList([]const u8) = .empty;
    defer packages.deinit(alloc);

    if (has_xbps_files) {
        var rindex_cmd: std.ArrayList([]const u8) = .empty;
        defer rindex_cmd.deinit(alloc);
        try rindex_cmd.append(alloc, "xbps-rindex");
        try rindex_cmd.append(alloc, "-a");

        for (pos_args.items) |arg| {
            if (std.mem.endsWith(u8, arg, ".xbps")) {
                try rindex_cmd.append(alloc, arg);
                const dir = std.fs.path.dirname(arg) orelse ".";
                if (!containsStr(repo_dirs.items, dir)) {
                    try repo_dirs.append(alloc, dir);
                }
                try packages.append(alloc, extractPackageName(std.fs.path.basename(arg)));
            } else {
                try packages.append(alloc, arg);
            }
        }

        try printOut(io, "Indexing local package(s)...\n", .{});
        const rindex_status = try runCommand(io, rindex_cmd.items);
        if (rindex_status != 0) return rindex_status;
    } else {
        const first_is_dir = (try runCommand(io, &.{ "test", "-d", pos_args.items[0] })) == 0;
        if (first_is_dir and pos_args.items.len == 1) {
            try printErr(io, "Usage: kyo install --local <file.xbps... | dir package...>\n", .{});
            return 1;
        }

        const repo_dir = if (first_is_dir) pos_args.items[0] else ".";
        const pkg_slice = if (first_is_dir) pos_args.items[1..] else pos_args.items;

        try repo_dirs.append(alloc, repo_dir);
        try packages.appendSlice(alloc, pkg_slice);

        try printOut(io, "Indexing local repository {s}...\n", .{repo_dir});
        const rindex_status = try indexLocalDir(io, repo_dir);
        if (rindex_status != 0) return rindex_status;
    }

    const pkg_list = try std.mem.join(alloc, " ", packages.items);
    defer alloc.free(pkg_list);
    try printOut(io, "Installing local {s}...\n", .{pkg_list});

    var command: std.ArrayList([]const u8) = .empty;
    defer command.deinit(alloc);
    try command.append(alloc, "xbps-install");
    try command.appendSlice(alloc, flags.items);
    for (repo_dirs.items) |dir| {
        try command.append(alloc, "-R");
        try command.append(alloc, dir);
    }
    try command.appendSlice(alloc, packages.items);

    return runPrivileged(io, alloc, path, command.items);
}

pub fn install(io: std.Io, alloc: std.mem.Allocator, path: []const u8, args: []const []const u8) !u8 {
    var is_local = false;
    var filtered_args: std.ArrayList([]const u8) = .empty;
    defer filtered_args.deinit(alloc);

    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--local")) {
            is_local = true;
        } else {
            try filtered_args.append(alloc, arg);
        }
    }

    if (is_local) {
        return installLocal(io, alloc, path, filtered_args.items);
    }

    if (filtered_args.items.len != 0) {
        const list = try std.mem.join(alloc, " ", filtered_args.items);
        defer alloc.free(list);
        try printOut(io, "Installing {s}...\n", .{list});
    } else {
        try printOut(io, "Installing...\n", .{});
    }

    var command: std.ArrayList([]const u8) = .empty;
    defer command.deinit(alloc);
    try command.append(alloc, "xbps-install");
    try command.append(alloc, "-S");
    try command.appendSlice(alloc, filtered_args.items);
    return runPrivileged(io, alloc, path, command.items);
}

pub fn update(io: std.Io, alloc: std.mem.Allocator, path: []const u8) !u8 {
    try printOut(io, "Updating...\n", .{});
    const command = &[_][]const u8{ "xbps-install", "-Syu" };
    return runPrivileged(io, alloc, path, command);
}

pub fn clean(io: std.Io, alloc: std.mem.Allocator, path: []const u8) !u8 {
    try printOut(io, "Cleaning...\n", .{});
    const command = &[_][]const u8{ "xbps-remove", "-oO" };
    return runPrivileged(io, alloc, path, command);
}

pub fn remove(io: std.Io, alloc: std.mem.Allocator, path: []const u8, args: []const []const u8) !u8 {
    if (args.len != 0) {
        const list = try std.mem.join(alloc, " ", args);
        defer alloc.free(list);
        try printOut(io, "Removing {s}...\n", .{list});
    } else {
        try printOut(io, "Removing...\n", .{});
    }

    var command: std.ArrayList([]const u8) = .empty;
    defer command.deinit(alloc);
    try command.append(alloc, "xbps-remove");
    try command.append(alloc, "-o");
    try command.appendSlice(alloc, args);
    return runPrivileged(io, alloc, path, command.items);
}

pub fn search(io: std.Io, alloc: std.mem.Allocator, path: []const u8, args: []const []const u8) !u8 {
    if (args.len != 0) {
        const list = try std.mem.join(alloc, " ", args);
        defer alloc.free(list);
        try printOut(io, "Searching for {s}...\n", .{list});
    } else {
        try printOut(io, "Searching...\n", .{});
    }

    var command: std.ArrayList([]const u8) = .empty;
    defer command.deinit(alloc);
    try command.append(alloc, "xbps-query");
    try command.append(alloc, "-Rs");
    try command.appendSlice(alloc, args);
    return runPrivileged(io, alloc, path, command.items);
}

pub fn listPackages(io: std.Io, alloc: std.mem.Allocator, args: []const []const u8) !u8 {
    try printOut(io, "Installed packages:\n", .{});

    var command: std.ArrayList([]const u8) = .empty;
    defer command.deinit(alloc);
    try command.append(alloc, "xbps-query");
    try command.append(alloc, "-l");
    try command.appendSlice(alloc, args);
    return runCommand(io, command.items);
}

pub fn info(io: std.Io, alloc: std.mem.Allocator, args: []const []const u8) !u8 {
    if (args.len == 0) {
        try printErr(io, "Usage: kyo info <package...>\n", .{});
        return 1;
    }

    var command: std.ArrayList([]const u8) = .empty;
    defer command.deinit(alloc);
    try command.append(alloc, "xbps-query");
    try command.append(alloc, "-RS");
    try command.appendSlice(alloc, args);
    return runCommand(io, command.items);
}

pub fn printVersion(io: std.Io) !void {
    try printOut(io, "kyo {s}\n", .{version});
}

pub fn usage(io: std.Io) !void {
    var buffer: [1024]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(io, &buffer);
    try writer.interface.writeAll(
        \\Usage: kyo {install|update|remove|search|info|list|clean} [arguments...]
        \\
        \\Commands:
        \\  install, i   [--local] <package...|file.xbps...>   Install packages (or local .xbps)
        \\  update, u                    Update the system
        \\  remove, r    <package...>   Remove packages (with -o)
        \\  search, s    <term...>      Search for packages
        \\  info, -i     <package...>   Show package information
        \\  list, -l     [pattern]      List installed packages
        \\  clean, c                     Clean orphans and obsolete packages
        \\
        \\Run with no arguments to open the interactive menu.
        \\  help, -h, --h, --help       Show this help
        \\  version, -v, --version      Show the version
        \\
    );
    try writer.interface.flush();
}

pub fn dispatch(alloc: std.mem.Allocator, io: std.Io, path: []const u8, cmd: []const u8, rest: []const []const u8) !u8 {
    if (std.mem.eql(u8, cmd, "install") or std.mem.eql(u8, cmd, "i")) return install(io, alloc, path, rest);
    if (std.mem.eql(u8, cmd, "update") or std.mem.eql(u8, cmd, "u")) return update(io, alloc, path);
    if (std.mem.eql(u8, cmd, "remove") or std.mem.eql(u8, cmd, "r")) return remove(io, alloc, path, rest);
    if (std.mem.eql(u8, cmd, "search") or std.mem.eql(u8, cmd, "s")) return search(io, alloc, path, rest);
    if (std.mem.eql(u8, cmd, "info") or std.mem.eql(u8, cmd, "-i") or
        std.mem.eql(u8, cmd, "--i") or std.mem.eql(u8, cmd, "-info") or
        std.mem.eql(u8, cmd, "--info"))
        return info(io, alloc, rest);
    if (std.mem.eql(u8, cmd, "list") or std.mem.eql(u8, cmd, "-l") or
        std.mem.eql(u8, cmd, "--l") or std.mem.eql(u8, cmd, "-list") or
        std.mem.eql(u8, cmd, "--list"))
        return listPackages(io, alloc, rest);
    if (std.mem.eql(u8, cmd, "clean") or std.mem.eql(u8, cmd, "c")) return clean(io, alloc, path);

    try printErr(io, "Unknown command: {s}\n", .{cmd});
    try usage(io);
    return 1;
}
