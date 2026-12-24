//! Runs the program over a text in linear time.

const std = @import("std");
const regex = @import("../regex.zig");
const chars = @import("chars.zig");
const backtrack = @import("backtrack.zig");

const Allocator = std.mem.Allocator;

const Span = regex.Span;
const Match = regex.Match;
const Regex = regex.Regex;
const foldLower = chars.foldLower;
const Char = chars.Char;
const decodeAt = chars.decodeAt;
const unset = chars.unset;
const assertHolds = chars.assertHolds;
const Frame = backtrack.Frame;

/// Threads waiting at consuming instructions, in priority order, each with
/// its capture slots.
const ThreadList = struct {
    pcs: std.ArrayList(u32) = .empty,
    caps: std.ArrayList(usize) = .empty,

    fn clear(self: *ThreadList) void {
        self.pcs.clearRetainingCapacity();
        self.caps.clearRetainingCapacity();
    }
};

pub const Vm = struct {
    re: *const Regex,
    text: []const u8,
    nslots: usize,
    /// Generation in which each instruction was last reached, so a closure
    /// visits it at most once per position.
    mark: []u32,
    generation: u32 = 0,
    work: []usize,
    best: []usize,
    found: bool = false,
    stack: std.ArrayList(Frame) = .empty,
    clist: ThreadList = .{},
    nlist: ThreadList = .{},

    pub fn init(re: *const Regex, text: []const u8) Allocator.Error!Vm {
        const nslots = re.slots;
        const mark = try re.allocator.alloc(u32, re.insts.len);
        @memset(mark, 0);
        return .{
            .re = re,
            .text = text,
            .nslots = nslots,
            .mark = mark,
            .work = try re.allocator.alloc(usize, nslots),
            .best = try re.allocator.alloc(usize, nslots),
        };
    }

    pub fn deinit(self: *Vm) void {
        const gpa = self.re.allocator;
        self.nlist.caps.deinit(gpa);
        self.nlist.pcs.deinit(gpa);
        self.clist.caps.deinit(gpa);
        self.clist.pcs.deinit(gpa);
        self.stack.deinit(gpa);
        gpa.free(self.best);
        gpa.free(self.work);
        gpa.free(self.mark);
    }

    pub fn run(self: *Vm) Allocator.Error!?Match {
        const text = self.text;
        var pos: usize = 0;
        self.generation += 1;
        while (true) {
            // Later starts only matter until something has matched.
            if (!self.found) {
                @memset(self.work, unset);
                try self.addThread(&self.clist, 0, pos);
            }
            if (self.clist.pcs.items.len == 0 and (self.found or pos >= text.len)) break;

            const ch: ?Char = if (pos < text.len) decodeAt(text, pos) else null;
            self.generation += 1;
            self.nlist.clear();
            for (self.clist.pcs.items, 0..) |pc, index| {
                const caps = self.clist.caps.items[index * self.nslots ..][0..self.nslots];
                if (self.found and caps[0] > self.best[0]) continue;
                const advance = switch (self.re.insts[pc]) {
                    .match => {
                        if (!self.found or caps[0] < self.best[0] or (caps[0] == self.best[0] and caps[1] > self.best[1])) {
                            @memcpy(self.best, caps);
                            self.found = true;
                        }
                        continue;
                    },
                    .char => |want| if (ch) |got| self.charEquals(want, got.cp) else false,
                    .any => ch != null,
                    .set => |set| if (ch) |got| self.re.sets[set].matches(got.cp, self.re.icase) else false,
                    else => unreachable,
                };
                if (advance) {
                    @memcpy(self.work, caps);
                    try self.addThread(&self.nlist, pc + 1, pos + ch.?.len);
                }
            }
            const step = ch orelse break;
            pos += step.len;
            std.mem.swap(ThreadList, &self.clist, &self.nlist);
        }
        if (!self.found) return null;

        const groups = try self.re.allocator.alloc(?Span, self.re.groups + 1);
        for (groups, 0..) |*group, i| {
            const start = self.best[2 * i];
            const end = self.best[2 * i + 1];
            group.* = if (start == unset or end == unset) null else .{ .start = start, .end = end };
        }
        return .{ .groups = groups };
    }

    fn charEquals(self: *const Vm, want: u21, got: u21) bool {
        if (want == got) return true;
        return self.re.icase and foldLower(want) == foldLower(got);
    }

    /// Follows every non-consuming instruction reachable from `start` at
    /// `pos`, in priority order, adding the consuming ones to `list` with the
    /// slots in `work`. Slot writes are undone on the way back, so `work` ends
    /// as it began.
    fn addThread(self: *Vm, list: *ThreadList, start: u32, pos: usize) Allocator.Error!void {
        const gpa = self.re.allocator;
        try self.stack.append(gpa, .{ .explore = start });
        while (self.stack.pop()) |frame| {
            var pc = switch (frame) {
                .restore => |r| {
                    self.work[r.slot] = r.value;
                    continue;
                },
                .explore => |target| target,
            };
            while (true) {
                // A progress check's outcome depends on the thread's slots, so
                // a later path may pass where an earlier one failed. It cannot
                // loop: the iteration it ends began with a marked `save`.
                if (self.re.insts[pc] != .progress) {
                    if (self.mark[pc] == self.generation) break;
                    self.mark[pc] = self.generation;
                }
                switch (self.re.insts[pc]) {
                    .jmp => |target| pc = target,
                    .split => |targets| {
                        try self.stack.append(gpa, .{ .explore = targets[1] });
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
                        if (self.work[p.start] != pos) {
                            try self.setSlot(p.flag, 1);
                            pc += 1;
                        } else if (self.work[p.flag] == unset) {
                            pc = p.exit;
                        } else {
                            break;
                        }
                    },
                    .assert => |a| {
                        if (!assertHolds(a, self.text, pos)) break;
                        pc += 1;
                    },
                    .backref => unreachable,
                    .char, .any, .set, .match => {
                        try list.pcs.append(gpa, pc);
                        try list.caps.appendSlice(gpa, self.work);
                        break;
                    },
                }
            }
        }
    }

    fn setSlot(self: *Vm, slot: u32, value: usize) Allocator.Error!void {
        try self.stack.append(self.re.allocator, .{ .restore = .{ .slot = slot, .value = self.work[slot] } });
        self.work[slot] = value;
    }
};
