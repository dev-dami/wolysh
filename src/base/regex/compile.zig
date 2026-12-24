//! Turns the tree into a program.

const std = @import("std");
const regex = @import("../regex.zig");
const chars = @import("chars.zig");
const parse = @import("parse.zig");

const Allocator = std.mem.Allocator;

const Error = regex.Error;
const Assert = chars.Assert;
const Node = parse.Node;

/// Program size limit; counted repetition multiplies a pattern's size.
const max_insts = 100_000;

// --- code generation -----------------------------------------------------------

pub const Inst = union(enum) {
    char: u21,
    any,
    set: u32,
    /// Try the first target before the second.
    split: [2]u32,
    jmp: u32,
    save: u32,
    assert: Assert,
    /// Matches the text a group captured earlier.
    backref: u32,
    /// Sets a loop's "has iterated" slot to 1 (`on`) or unset.
    flag: struct { slot: u32, on: bool },
    /// Ends an iteration of a loop whose body can match empty. An iteration
    /// that consumed nothing leaves the loop at `exit` if it was the first one
    /// and fails otherwise, so empty iterations neither repeat forever nor
    /// replace the captures of a real one.
    progress: struct { start: u32, flag: u32, exit: u32 },
    match,
};

pub const Compiler = struct {
    arena: Allocator,
    insts: std.ArrayList(Inst) = .empty,
    /// First slot after the capture slots; loop `n` uses the two after
    /// `loop_base + 2n`.
    loop_base: u32,

    pub fn emit(self: *Compiler, inst: Inst) Error!u32 {
        if (self.insts.items.len >= max_insts) return error.TooBig;
        try self.insts.append(self.arena, inst);
        return @intCast(self.insts.items.len - 1);
    }

    fn here(self: *const Compiler) u32 {
        return @intCast(self.insts.items.len);
    }

    pub fn gen(self: *Compiler, node: Node) Error!void {
        switch (node) {
            .empty => {},
            .char => |c| _ = try self.emit(.{ .char = c }),
            .any => _ = try self.emit(.any),
            .set => |index| _ = try self.emit(.{ .set = index }),
            .assert => |a| _ = try self.emit(.{ .assert = a }),
            .backref => |n| _ = try self.emit(.{ .backref = n }),
            .group => |g| {
                _ = try self.emit(.{ .save = 2 * g.index });
                try self.gen(g.child.*);
                _ = try self.emit(.{ .save = 2 * g.index + 1 });
            },
            .concat => |items| for (items) |item| try self.gen(item),
            .alternate => |branches| {
                var jumps: std.ArrayList(u32) = .empty;
                for (branches[0 .. branches.len - 1]) |branch| {
                    const split = try self.emit(.{ .split = .{ 0, 0 } });
                    try self.gen(branch);
                    try jumps.append(self.arena, try self.emit(.{ .jmp = 0 }));
                    self.insts.items[split].split = .{ split + 1, self.here() };
                }
                try self.gen(branches[branches.len - 1]);
                for (jumps.items) |jump| self.insts.items[jump].jmp = self.here();
            },
            .repeat => |r| {
                var i: u32 = 0;
                while (i < r.min) : (i += 1) try self.gen(r.child.*);
                const start = self.loop_base + 2 * (r.loop orelse 0);
                const flag = start + 1;
                if (r.loop != null) _ = try self.emit(.{ .flag = .{ .slot = flag, .on = r.min > 0 } });
                // Every split and progress check below exits to the end.
                var exits: std.ArrayList(u32) = .empty;
                const count = r.max orelse r.min + 1;
                const first = self.here();
                while (i < count) : (i += 1) {
                    try exits.append(self.arena, try self.emit(.{ .split = .{ 0, 0 } }));
                    if (r.loop != null) _ = try self.emit(.{ .save = start });
                    try self.gen(r.child.*);
                    if (r.loop != null) try exits.append(self.arena, try self.emit(.{ .progress = .{ .start = start, .flag = flag, .exit = 0 } }));
                }
                if (r.max == null) _ = try self.emit(.{ .jmp = first });
                const end = self.here();
                for (exits.items) |at| switch (self.insts.items[at]) {
                    .split => self.insts.items[at].split = .{ at + 1, end },
                    .progress => self.insts.items[at].progress.exit = end,
                    else => unreachable,
                };
            },
        }
    }
};
