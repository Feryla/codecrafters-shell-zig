const std = @import("std");

pub const FileOut = struct {
    path: []const u8,
    append: bool = false,
};

pub const OutType = union(enum) {
    std,
    file: FileOut,
    pub fn deinit(outType: OutType, allocator: std.mem.Allocator) void {
        switch (outType) {
            .std => {},
            .file => |f| {
                allocator.free(f.path);
            },
        }
    }
};

pub const Command = struct {
    out: OutType = OutType.std,
    err_out: OutType = OutType.std,
    args: std.ArrayList([]const u8),
    pub fn deinit(self: *Command, allocator: std.mem.Allocator) void {
        for (self.args.items) |item| {
            allocator.free(item);
        }
        self.args.deinit(allocator);
        self.out.deinit(allocator);
        self.err_out.deinit(allocator);
    }
};

pub const Operator = enum {
    pipe,
    and_then,
};

pub const ChainedCommand = struct {
    command: Command,
    next_op: ?Operator = null,
    pub fn deinit(self: *ChainedCommand, allocator: std.mem.Allocator) void {
        self.command.deinit(allocator);
    }
};

pub const Pipeline = struct {
    commands: []ChainedCommand,

    pub fn deinit(self: *Pipeline, allocator: std.mem.Allocator) void {
        for (self.commands) |*command| {
            command.deinit(allocator);
        }
        allocator.free(self.commands);
    }
};
