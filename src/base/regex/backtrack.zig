//! Runs a pattern with back-references, giving up after a fixed amount of work.

const std = @import("std");
const regex = @import("../regex.zig");
const chars = @import("chars.zig");

const Allocator = std.mem.Allocator;

const Span = regex.Span;
const Match = regex.Match;
const Regex = regex.Regex;
const foldLower = chars.foldLower;
const decodeAt = chars.decodeAt;
const unset = chars.unset;
const assertHolds = chars.assertHolds;

pub const Frame = union(enum) {
    explore: u32,
    restore: struct { slot: u32, value: usize },
};

/// Matches a pattern with back-references by trying every path, depth first,
/// from each start position in turn. The first start that matches wins, and
/// among its matches the longest; ties go to the earlier path. Gives up after
/// `step_limit` instructions, since such patterns can take exponential time.
pub const Backtracker = struct {
    const step_limit: usize = 20_000_000;

    const Task = union(enum) {
        explore: struct { pc: u32, pos: usize },
        restore: struct { slot: u32, value: usize },
    };

    re: *const Regex,
    text: []const u8,
    slots: []usize,
    best: []usize,
    found: bool = false,
    steps: usize = 0,
    stack: std.ArrayList(Task) = .empty,

    pub fn init(re: *const Regex, text: []const u8) Allocator.Error!Backtracker {
        const slots = try re.allocator.alloc(usize, re.slots);
        errdefer re.allocator.free(slots);
        return .{ .re = re, .text = text, .slots = slots, .best = try re.allocator.alloc(usize, re.slots) };
    }

    pub fn deinit(self: *Backtracker) void {
        const gpa = self.re.allocator;
        self.stack.deinit(gpa);
        gpa.free(self.best);
        gpa.free(self.slots);
    }

    pub fn run(self: *Backtracker) Allocator.Error!?Match {
        var start: usize = 0;
        while (true) {
            try self.explore(start);
            if (self.found or self.steps >= step_limit or start >= self.text.len) break;
            start += decodeAt(self.text, start).len;
        }
        // A search cut short has no trustworthy answer: the longest match may
        // lie beyond the point where it stopped.
        if (!self.found or self.steps >= step_limit) return null;

        const groups = try self.re.allocator.alloc(?Span, self.re.groups + 1);
        for (groups, 0..) |*group, i| {
            const first = self.best[2 * i];
            const last = self.best[2 * i + 1];
            group.* = if (first == unset or last == unset) null else .{ .start = first, .end = last };
        }
        return .{ .groups = groups };
    }

    fn setSlot(self: *Backtracker, slot: u32, value: usize) Allocator.Error!void {
        try self.stack.append(self.re.allocator, .{ .restore = .{ .slot = slot, .value = self.slots[slot] } });
        self.slots[slot] = value;
    }

    fn explore(self: *Backtracker, start: usize) Allocator.Error!void {
        const gpa = self.re.allocator;
        const insts = self.re.insts;
        const text = self.text;
        @memset(self.slots, unset);
        self.stack.clearRetainingCapacity();
        try self.stack.append(gpa, .{ .explore = .{ .pc = 0, .pos = start } });

        while (self.stack.pop()) |task| {
            var pc: u32 = undefined;
            var pos: usize = undefined;
            switch (task) {
                .restore => |r| {
                    self.slots[r.slot] = r.value;
                    continue;
                },
                .explore => |e| {
                    pc = e.pc;
                    pos = e.pos;
                },
            }
            path: while (true) {
                self.steps += 1;
                if (self.steps >= step_limit) return;
                switch (insts[pc]) {
                    .jmp => |target| pc = target,
                    .split => |targets| {
                        try self.stack.append(gpa, .{ .explore = .{ .pc = targets[1], .pos = pos } });
                        pc = targets[0];
                    },
                    .save => |slot| {
                        try self.setSlot(slot, pos);
                        pc += 1;
                    },
                    .flag => |f| {
                        try self.setSlot(f.slot, if (f.on) 1 else unset);
                        pc += 1;
                    },
                    .progress => |p| {
                        if (self.slots[p.start] != pos) {
                            try self.setSlot(p.flag, 1);
                            pc += 1;
                        } else if (self.slots[p.flag] == unset) {
                            pc = p.exit;
                        } else {
                            break :path;
                        }
                    },
                    .assert => |a| {
                        if (!assertHolds(a, text, pos)) break :path;
                        pc += 1;
                    },
                    .char => |want| {
                        if (pos >= text.len) break :path;
                        const got = decodeAt(text, pos);
                        const same = want == got.cp or (self.re.icase and foldLower(want) == foldLower(got.cp));
                        if (!same) break :path;
                        pos += got.len;
                        pc += 1;
                    },
                    .any => {
                        if (pos >= text.len) break :path;
                        pos += decodeAt(text, pos).len;
                        pc += 1;
                    },
                    .set => |index| {
                        if (pos >= text.len) break :path;
                        const got = decodeAt(text, pos);
                        if (!self.re.sets[index].matches(got.cp, self.re.icase)) break :path;
                        pos += got.len;
                        pc += 1;
                    },
                    .backref => |number| {
                        const first = self.slots[2 * number];
                        const last = self.slots[2 * number + 1];
                        if (first == unset or last == unset or last < first) break :path;
                        const captured = text[first..last];
                        if (pos + captured.len > text.len) break :path;
                        const here = text[pos..][0..captured.len];
                        const same = if (self.re.icase) std.ascii.eqlIgnoreCase(captured, here) else std.mem.eql(u8, captured, here);
                        if (!same) break :path;
                        pos += captured.len;
                        pc += 1;
                    },
                    .match => {
                        if (!self.found or self.slots[1] > self.best[1]) {
                            @memcpy(self.best, self.slots);
                            self.found = true;
                        }
                        break :path;
                    },
                }
            }
        }
    }
};
