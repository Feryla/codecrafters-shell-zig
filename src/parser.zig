const std = @import("std");
const testing = std.testing;
const types = @import("types.zig");

pub fn parseCommandPipeline(input: []const u8, allocator: std.mem.Allocator) !types.Pipeline {
    var arg_list = try std.ArrayList([]const u8).initCapacity(allocator, 1024);
    defer {
        for (arg_list.items) |item| {
            allocator.free(item);
        }
        arg_list.deinit(allocator);
    }

    var isInSingleQuote = false;
    var isInDoubleQuote = false;
    var isEscaped = false;
    var current_arg = try std.ArrayList(u8).initCapacity(allocator, 1024);
    defer current_arg.deinit(allocator);

    var chained_command_list = try std.ArrayList(types.ChainedCommand).initCapacity(allocator, 16);
    defer {
        for (chained_command_list.items) |*item| {
            item.deinit(allocator);
        }
        chained_command_list.deinit(allocator);
    }

    for (input) |char| {
        switch (char) {
            '\\' => {
                if (isEscaped or isInSingleQuote) {
                    try current_arg.append(allocator, char);
                } else {
                    isEscaped = true;
                    continue;
                }
            },
            '$' => {
                if (isEscaped) {
                    try current_arg.append(allocator, char);
                } else {
                    // do nothing for now
                }
            },
            '\'' => {
                if (isInDoubleQuote and isEscaped) {
                    try current_arg.append(allocator, '\\');
                }
                if (isInDoubleQuote or isEscaped) {
                    try current_arg.append(allocator, char);
                } else {
                    isInSingleQuote = !isInSingleQuote;
                }
            },
            '"' => {
                if (isEscaped or isInSingleQuote) {
                    try current_arg.append(allocator, char);
                } else {
                    isInDoubleQuote = !isInDoubleQuote;
                }
            },
            ' ' => {
                if (isInDoubleQuote and isEscaped) {
                    try current_arg.append(allocator, '\\');
                }
                if (isInSingleQuote or isInDoubleQuote or isEscaped) {
                    try current_arg.append(allocator, char);
                } else {
                    if (current_arg.items.len > 0) {
                        const arg = try current_arg.toOwnedSlice(allocator);
                        if (std.mem.eql(u8, arg, "&&")) {
                            const command: types.Command = try buildCommandFromArgList(&arg_list, allocator);
                            const chained_command = types.ChainedCommand{
                                .command = command,
                                .next_op = types.Operator.and_then,
                            };
                            try chained_command_list.append(allocator, chained_command);
                            allocator.free(arg);
                        } else if (std.mem.eql(u8, arg, "|")) {
                            const command: types.Command = try buildCommandFromArgList(&arg_list, allocator);
                            const chained_command = types.ChainedCommand{
                                .command = command,
                                .next_op = types.Operator.pipe,
                            };
                            try chained_command_list.append(allocator, chained_command);
                            allocator.free(arg);
                        } else {
                            try arg_list.append(allocator, arg);
                        }
                    }
                }
            },
            else => {
                if (isInDoubleQuote and isEscaped) {
                    try current_arg.append(allocator, '\\');
                }
                try current_arg.append(allocator, char);
            },
        }
        isEscaped = false;
    }
    if (current_arg.items.len > 0) {
        try arg_list.append(allocator, try current_arg.toOwnedSlice(allocator));
    }
    const command: types.Command = try buildCommandFromArgList(&arg_list, allocator);
    const chained_command = types.ChainedCommand{
        .command = command,
    };
    try chained_command_list.append(allocator, chained_command);
    return types.Pipeline{
        .commands = try chained_command_list.toOwnedSlice(allocator),
    };
}

fn buildCommandFromArgList(arg_list: *std.ArrayList([]const u8), allocator: std.mem.Allocator) !types.Command {
    var out: types.OutType = types.OutType.std;
    var err_out: types.OutType = types.OutType.std;
    if (arg_list.items.len > 2) {
        if (isStdOutRedirect(arg_list.items[arg_list.items.len - 2])) {
            out = types.OutType{ .file = .{ .path = arg_list.pop().? } };
            const redirect_arg = arg_list.pop().?;
            allocator.free(redirect_arg);
        } else if (isStdErrRedirect(arg_list.items[arg_list.items.len - 2])) {
            err_out = types.OutType{ .file = .{ .path = arg_list.pop().? } };
            const redirect_arg = arg_list.pop().?;
            allocator.free(redirect_arg);
        } else if (isStdOutRedirectAppend(arg_list.items[arg_list.items.len - 2])) {
            out = types.OutType{ .file = .{ .path = arg_list.pop().?, .append = true } };
            const redirect_arg = arg_list.pop().?;
            allocator.free(redirect_arg);
        } else if (isStdErrRedirectAppend(arg_list.items[arg_list.items.len - 2])) {
            err_out = types.OutType{ .file = .{ .path = arg_list.pop().?, .append = true } };
            const redirect_arg = arg_list.pop().?;
            allocator.free(redirect_arg);
        }
    }

    const command = types.Command{ .args = try arg_list.clone(allocator), .out = out, .err_out = err_out };
    arg_list.clearRetainingCapacity();
    return command;
}

fn isStdOutRedirect(arg: []const u8) bool {
    return ((arg.len == 1 and arg[0] == '>') or (arg.len == 2 and arg[0] == '1' and arg[1] == '>'));
}

fn isStdOutRedirectAppend(arg: []const u8) bool {
    return ((arg.len == 2 and arg[0] == '>' and arg[1] == '>') or (arg.len == 3 and arg[0] == '1' and arg[1] == '>' and arg[2] == '>'));
}

fn isStdErrRedirect(arg: []const u8) bool {
    return ((arg.len == 2 and arg[0] == '2' and arg[1] == '>'));
}

fn isStdErrRedirectAppend(arg: []const u8) bool {
    return ((arg.len == 3 and arg[0] == '2' and arg[1] == '>' and arg[2] == '>'));
}

test "basic argument parsing" {
    const allocator = testing.allocator;

    var args = try parseCommandPipeline("ls -la file.txt", allocator);
    defer {
        for (args.items) |arg| {
            allocator.free(arg);
        }
        args.deinit();
    }

    try testing.expect(args.items.len == 3);
    try testing.expectEqualStrings("ls", args.items[0]);
    try testing.expectEqualStrings("-la", args.items[1]);
    try testing.expectEqualStrings("file.txt", args.items[2]);
}

test "quoted argument parsing" {
    const allocator = testing.allocator;

    var args = try parseCommandPipeline("echo 'test stuff''stuff test'", allocator);
    defer {
        for (args.items) |arg| {
            allocator.free(arg);
        }
        args.deinit();
    }

    try testing.expect(args.items.len == 2);
    try testing.expectEqualStrings("echo", args.items[0]);
    try testing.expectEqualStrings("test stuffstuff test", args.items[1]);
}

test "quoted argument parsing with escapes" {
    const allocator = testing.allocator;

    var args = try parseCommandPipeline("echo \"test\\ \\ \\ \"test", allocator);
    defer {
        for (args.items) |arg| {
            allocator.free(arg);
        }
        args.deinit();
    }

    try testing.expect(args.items.len == 2);
    try testing.expectEqualStrings("echo", args.items[0]);
    try testing.expectEqualStrings("test   test", args.items[1]);
}
