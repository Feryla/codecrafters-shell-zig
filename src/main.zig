const std = @import("std");
const parser = @import("parser.zig");
const types = @import("types.zig");

const c = @cImport({
    @cInclude("stdio.h");
    @cInclude("readline/readline.h");
    @cInclude("readline/history.h");
});

const BuiltInCommand = enum { exit, echo, type, pwd, cd, history };

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer {
        const check = gpa.deinit();
        if (check == .leak) {
            std.debug.print("Memory leaks detected!\n", .{});
        }
    }
    const allocator = gpa.allocator();

    var stdout_buffer: [1024]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&stdout_buffer);
    const stdout = &stdout_writer.interface;

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer = std.fs.File.stderr().writer(&stderr_buffer);
    const stderr = &stderr_writer.interface;

    c.rl_attempted_completion_function = &completion_function;

    init_history(allocator) catch {};

    repl_loop: while (true) {
        const rl_input = c.readline("$ ");
        if (rl_input == null) {
            break;
        }
        const input: []const u8 = std.mem.span(rl_input);

        var pipeline: types.Pipeline = try parser.parseCommandPipeline(input, allocator);
        defer pipeline.deinit(allocator);
        c.add_history(rl_input);
        std.c.free(rl_input);

        var prev_fd_read: std.posix.fd_t = 0;
        var num_forks: u8 = 0;

        const stdin_fd = try std.posix.dup(0);
        const stdout_fd = try std.posix.dup(1);
        //const stderr_fd = try std.posix.dup(2);

        for (pipeline.commands) |chained_command| {
            if (chained_command.command.args.items.len == 0) continue;
            var pipe: ?[2]std.posix.fd_t = null;
            if (chained_command.next_op == types.Operator.pipe) {
                pipe = try std.posix.pipe();
            }

            const command_string = chained_command.command.args.items[0];
            const builtin_command_optional: ?BuiltInCommand = std.meta.stringToEnum(BuiltInCommand, command_string);
            if (builtin_command_optional) |builtin_command| {
                if (builtin_command == .exit) break :repl_loop;
                try set_up_pipes(prev_fd_read, pipe);
                const original_fds = try set_up_redirects(&chained_command.command);
                try execute_builtin(builtin_command, &chained_command.command.args, stdout, allocator);
                try stdout.flush();
                try stderr.flush();
                try clean_up_redirects(original_fds);
                if (pipe) |p| {
                    prev_fd_read = p[0];
                    try std.posix.dup2(stdout_fd, 1);
                    std.posix.close(p[1]);
                } else if (prev_fd_read > 0) {
                    try std.posix.dup2(stdin_fd, 0);
                    prev_fd_read = 0;
                }
                continue;
            }

            const pid = try std.posix.fork();
            switch (pid) {
                0 => {
                    try set_up_pipes(prev_fd_read, pipe);
                    _ = try set_up_redirects(&chained_command.command);
                    try execute_external_command(&chained_command.command, stdout, allocator);
                    try stdout.flush();
                    try stderr.flush();
                    std.posix.exit(0);
                },
                else => {
                    if (pipe) |p| {
                        prev_fd_read = p[0];
                        std.posix.close(p[1]);
                    }
                    num_forks += 1;
                    continue;
                },
            }
        }

        for (0..num_forks) |_| {
            _ = std.posix.waitpid(-1, 0);
        }
    }
    persist_history(allocator) catch {};
}

fn completion_function(text: [*c]const u8, start: c_int, end: c_int) callconv(.c) [*c][*c]u8 {
    _ = end;
    _ = start;
    return c.rl_completion_matches(text, &command_generator);
}

fn command_generator(text: [*c]const u8, state: c_int) callconv(.c) [*c]u8 {
    const prefix: []const u8 = std.mem.span(text);

    // Struct defined inside function is static and persists through calls.
    const S = struct {
        const allocator = std.heap.page_allocator;
        var built_in_index: usize = 0;
        var external_matches: ?std.ArrayList([]const u8) = null;
        var external_matches_index: usize = 0;
    };

    if (state == 0) {
        S.built_in_index = 0;
        S.external_matches = get_external_matches(prefix, S.allocator) catch {
            return null;
        };
        S.external_matches_index = 0;
    }

    const built_ins = std.meta.tags(BuiltInCommand);
    for (S.built_in_index..built_ins.len) |i| {
        S.built_in_index += 1;
        const name = @tagName(built_ins[i]);
        if (std.mem.startsWith(u8, name, prefix)) {
            const result: [*c]u8 = @ptrCast(std.c.malloc(name.len + 1) orelse return null);
            @memcpy(result[0..name.len], name);
            result[name.len] = 0;
            return result;
        }
    }

    if (S.external_matches) |external_matches| {
        for (S.external_matches_index..external_matches.items.len) |i| {
            S.external_matches_index += 1;
            const name = external_matches.items[i];
            if (std.mem.startsWith(u8, name, prefix)) {
                const result: [*c]u8 = @ptrCast(std.c.malloc(name.len + 1) orelse return null);
                @memcpy(result[0..name.len], name);
                result[name.len] = 0;
                return result;
            }
        }
    }

    if (S.external_matches) |*external_matches| {
        for (external_matches.items) |item| {
            S.allocator.free(item);
        }
        external_matches.deinit(S.allocator);
        S.external_matches = null;
    }

    return null;
}

fn get_external_matches(prefix: []const u8, allocator: std.mem.Allocator) !std.ArrayList([]const u8) {
    var matches = try std.ArrayList([]const u8).initCapacity(allocator, 32);
    const path_env = try std.process.getEnvVarOwned(allocator, "PATH");
    defer allocator.free(path_env);

    var paths = std.mem.splitScalar(u8, path_env, ':');
    while (paths.next()) |path| {
        var dir = std.fs.openDirAbsolute(path, .{ .iterate = true }) catch continue;
        defer dir.close();

        var iter = dir.iterate();
        while (iter.next() catch null) |entry| {
            if (entry.kind == .file) {
                if (std.mem.startsWith(u8, entry.name, prefix)) {
                    const stat = dir.statFile(entry.name) catch continue;
                    const is_executable = stat.mode & std.posix.S.IXUSR != 0;
                    if (is_executable) {
                        const copy = allocator.dupe(u8, entry.name) catch continue;
                        matches.append(allocator, copy) catch continue;
                    }
                }
            }
        }
    }
    return matches;
}

fn set_up_pipes(prev_fd_read: std.posix.fd_t, pipe: ?[2]std.posix.fd_t) !void {
    if (prev_fd_read != 0) {
        try std.posix.dup2(prev_fd_read, 0);
        std.posix.close(prev_fd_read);
    }
    if (pipe) |p| {
        try std.posix.dup2(p[1], 1);
    }
}

fn set_up_redirects(command: *const types.Command) ![2]std.posix.fd_t {
    var fds: [2]std.posix.fd_t = .{ 0, 0 };
    switch (command.out) {
        .std => {},
        .file => |file_out| {
            const flags: std.posix.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = file_out.append };
            const path = file_out.path;
            const fd = try std.posix.open(path, flags, 0o644);
            fds[0] = try std.posix.dup(1);
            try std.posix.dup2(fd, 1);
        },
    }

    switch (command.err_out) {
        .std => {},
        .file => |file_out| {
            const flags: std.posix.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = file_out.append };
            const path = file_out.path;
            const fd = try std.posix.open(path, flags, 0o644);
            fds[1] = try std.posix.dup(2);
            try std.posix.dup2(fd, 2);
        },
    }
    return fds;
}

fn clean_up_redirects(original_fds: [2]std.posix.fd_t) !void {
    if (original_fds[0] != 0) {
        try std.posix.dup2(original_fds[0], 1);
    }

    if (original_fds[1] != 0) {
        try std.posix.dup2(original_fds[1], 2);
    }
}

fn execute_external_command(command: *const types.Command, stdout: *std.io.Writer, allocator: std.mem.Allocator) !void {
    const command_string = command.args.items[0];
    const command_path_opt = try get_external_command(command_string, allocator);

    if (command_path_opt) |command_path| {
        defer allocator.free(command_path);

        // Convert to null terminated
        const path_z = try allocator.dupeZ(u8, command_path);

        const args_z = try allocator.allocSentinel(?[*:0]const u8, command.args.items.len, null);

        for (command.args.items, 0..) |arg, i| {
            args_z[i] = (try allocator.dupeZ(u8, arg)).ptr;
        }

        const envp: [*:null]const ?[*:0]const u8 = @ptrCast(std.os.environ.ptr);
        const result = std.posix.execveZ(path_z.ptr, args_z, envp);
        switch (result) {
            else => {
                try stdout.print("failed to run\n", .{});
            },
        }
    } else {
        try stdout.print("{s}: not found\n", .{command_string});
    }
}

fn get_external_command(command_string: []const u8, allocator: std.mem.Allocator) !?[]const u8 {
    const path_env = try std.process.getEnvVarOwned(allocator, "PATH");
    defer allocator.free(path_env);

    var paths = std.mem.splitScalar(u8, path_env, ':');
    while (paths.next()) |path| {
        const slices = [_][]const u8{ path, "/", command_string };
        const command_path: []const u8 = try std.mem.concat(allocator, u8, &slices);
        const file = std.fs.openFileAbsolute(command_path, .{}) catch {
            continue;
        };
        const stat = try file.stat();
        const is_executable = stat.mode & std.posix.S.IXUSR != 0;
        if (is_executable) {
            return command_path;
        }
    }
    return null;
}

fn execute_builtin(command: BuiltInCommand, args: *const std.ArrayList([]const u8), stdout: *std.io.Writer, allocator: std.mem.Allocator) !void {
    switch (command) {
        BuiltInCommand.exit => {},
        BuiltInCommand.echo => {
            var first: bool = true;
            for (args.items[1..]) |item| {
                if (!first) {
                    try stdout.print(" ", .{});
                } else {
                    first = false;
                }
                try stdout.print("{s}", .{item});
            }
            try stdout.print("\n", .{});
        },
        BuiltInCommand.pwd => {
            const cwd = try std.process.getCwdAlloc(allocator);
            defer allocator.free(cwd);
            try stdout.print("{s}\n", .{cwd});
        },
        BuiltInCommand.cd => {
            var new_path: []const u8 = undefined;
            if (args.items.len > 1) {
                new_path = args.items[1];
            } else {
                new_path = "~";
            }

            if (std.mem.eql(u8, new_path, "~")) {
                const home_env = try std.process.getEnvVarOwned(allocator, "HOME");
                new_path = home_env;
            }

            std.process.changeCurDir(new_path) catch {
                try stdout.print("cd: {s}: No such file or directory\n", .{new_path});
            };
        },
        BuiltInCommand.type => {
            var sub_command_string: []const u8 = undefined;
            if (args.items.len > 1) {
                sub_command_string = args.items[1];
            } else {
                return;
            }
            _ = std.meta.stringToEnum(BuiltInCommand, sub_command_string) orelse {
                const external_command_optional = try get_external_command(sub_command_string, allocator);
                if (external_command_optional) |extenal_command| {
                    try stdout.print("{s} is {s}\n", .{ sub_command_string, extenal_command });
                    //allocator.free(extenal_command);
                } else {
                    try stdout.print("{s}: not found\n", .{sub_command_string});
                }
                return;
            };

            try stdout.print("{s} is a shell builtin\n", .{sub_command_string});
        },
        BuiltInCommand.history => {
            var limit: usize = 0;
            if (args.items.len == 2) {
                limit = std.fmt.parseInt(usize, args.items[1], 10) catch {
                    return error.InvalidNumber;
                };
            }

            if (args.items.len == 3) {
                if (std.mem.eql(u8, args.items[1], "-r")) {
                    const path = try allocator.dupeZ(u8, args.items[2]);
                    defer allocator.free(path);
                    _ = c.read_history(path);
                    return;
                } else if (std.mem.eql(u8, args.items[1], "-w")) {
                    const path = try allocator.dupeZ(u8, args.items[2]);
                    defer allocator.free(path);
                    _ = c.write_history(path);
                    return;
                } else if (std.mem.eql(u8, args.items[1], "-a")) {
                    const path = try allocator.dupeZ(u8, args.items[2]);
                    defer allocator.free(path);
                    append_history(path);
                    return;
                }
            }

            const history = c.history_list();
            if (history == null) return;
            var i: usize = 0;
            if (limit > 0 and limit < std.mem.len(history)) {
                i = std.mem.len(history) - limit;
            }
            if (i < 0) i = 0;
            while (history[i]) |entry| : (i += 1) {
                try stdout.print("{d}  {s}\n", .{ i + 1, std.mem.span(entry.*.line) });
            }
        },
    }
}

fn init_history(allocator: std.mem.Allocator) !void {
    const hist_env = try std.process.getEnvVarOwned(allocator, "HISTFILE");
    defer allocator.free(hist_env);

    const path = try allocator.dupeZ(u8, hist_env);
    defer allocator.free(path);
    _ = c.read_history(path);
    return;
}

fn persist_history(allocator: std.mem.Allocator) !void {
    const hist_env = try std.process.getEnvVarOwned(allocator, "HISTFILE");
    defer allocator.free(hist_env);

    const path = try allocator.dupeZ(u8, hist_env);
    defer allocator.free(path);
    _ = c.write_history(path);
    return;
}

fn append_history(path: [:0]u8) void {
    const HIST = struct {
        var last_append_count: c_int = 0;
    };

    var n: c_int = 1000;
    if (c.history_get_history_state()) |state| {
        n = state.*.length - @as(c_int, @intCast(HIST.last_append_count));
    }
    _ = c.append_history(n, path);
    if (c.history_get_history_state()) |state| {
        HIST.last_append_count = state.*.length;
    }
    return;
}
