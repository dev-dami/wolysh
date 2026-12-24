//! Reads a pattern into a tree.

const std = @import("std");
const regex = @import("../regex.zig");
const chars = @import("chars.zig");

const Allocator = std.mem.Allocator;

const Error = regex.Error;
const Assert = chars.Assert;
const Class = chars.Class;
const class_names = chars.class_names;
const Range = chars.Range;
const Set = chars.Set;
const decodeAt = chars.decodeAt;

/// Patterns that nest or stack quantifiers deeper than this are rejected,
/// which bounds recursion in the parser and code generator.
const max_nesting = 1000;

/// Largest `{m,n}` bound, as in glibc.
const dup_max = 0x7fff;

// --- parsing -----------------------------------------------------------------

pub const Node = union(enum) {
    empty,
    char: u21,
    any,
    set: u32,
    assert: Assert,
    group: struct { index: u32, child: *const Node },
    /// `\1` to `\9`: the text the numbered group matched.
    backref: u32,
    concat: []const Node,
    alternate: []const Node,
    /// `loop` numbers the progress-check slots of a repeat whose body can
    /// match empty and that has optional iterations.
    repeat: struct { child: *const Node, min: u32, max: ?u32, loop: ?u32 },
};

/// Whether `node` can match the empty string.
fn nullable(node: Node) bool {
    return switch (node) {
        .empty, .assert, .backref => true,
        .char, .any, .set => false,
        .group => |g| nullable(g.child.*),
        .concat => |items| for (items) |item| {
            if (!nullable(item)) break false;
        } else true,
        .alternate => |branches| for (branches) |branch| {
            if (nullable(branch)) break true;
        } else false,
        .repeat => |r| r.min == 0 or nullable(r.child.*),
    };
}

pub const Parser = struct {
    arena: Allocator,
    src: []const u8,
    pos: usize = 0,
    groups: u32 = 0,
    loops: u32 = 0,
    depth: u32 = 0,
    backrefs: bool = false,
    sets: std.ArrayList(Set) = .empty,

    pub fn parseAlternation(self: *Parser) Error!Node {
        var branches: std.ArrayList(Node) = .empty;
        try branches.append(self.arena, try self.parseBranch());
        while (self.pos < self.src.len and self.src[self.pos] == '|') {
            self.pos += 1;
            try branches.append(self.arena, try self.parseBranch());
        }
        if (branches.items.len == 1) return branches.items[0];
        return .{ .alternate = branches.items };
    }

    fn parseBranch(self: *Parser) Error!Node {
        var items: std.ArrayList(Node) = .empty;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == '|' or (c == ')' and self.depth > 0)) break;
            const atom = try self.parseAtom();
            try items.append(self.arena, try self.parseQuantifiers(atom));
        }
        return switch (items.items.len) {
            0 => .empty,
            1 => items.items[0],
            else => .{ .concat = items.items },
        };
    }

    fn parseAtom(self: *Parser) Error!Node {
        const c = self.src[self.pos];
        switch (c) {
            '(' => {
                self.pos += 1;
                self.depth += 1;
                if (self.depth > max_nesting) return error.TooBig;
                self.groups += 1;
                const index = self.groups;
                const child = try self.parseAlternation();
                if (self.pos >= self.src.len or self.src[self.pos] != ')') return error.UnmatchedParen;
                self.pos += 1;
                self.depth -= 1;
                return .{ .group = .{ .index = index, .child = try self.box(child) } };
            },
            '.' => {
                self.pos += 1;
                return .any;
            },
            '^', '$' => {
                self.pos += 1;
                return .{ .assert = if (c == '^') .start else .end };
            },
            '[' => return .{ .set = try self.parseBracket() },
            '*', '+', '?', '{' => return error.BadRepetition,
            '\\' => return self.parseEscape(),
            else => {
                const ch = decodeAt(self.src, self.pos);
                self.pos += ch.len;
                return .{ .char = ch.cp };
            },
        }
    }

    fn parseEscape(self: *Parser) Error!Node {
        if (self.pos + 1 >= self.src.len) return error.TrailingBackslash;
        const c = self.src[self.pos + 1];
        self.pos += 2;
        return switch (c) {
            '1'...'9' => blk: {
                const number: u32 = c - '0';
                if (number > self.groups) break :blk error.BadBackReference;
                self.backrefs = true;
                break :blk .{ .backref = number };
            },
            'w', 'W' => .{ .set = try self.addSet(.{ .ranges = &.{}, .classes = .initOne(.word), .negated = c == 'W' }) },
            's', 'S' => .{ .set = try self.addSet(.{ .ranges = &.{}, .classes = .initOne(.space), .negated = c == 'S' }) },
            'b' => .{ .assert = .word_boundary },
            'B' => .{ .assert = .not_word_boundary },
            '<' => .{ .assert = .word_start },
            '>' => .{ .assert = .word_end },
            '`' => .{ .assert = .start },
            '\'' => .{ .assert = .end },
            else => blk: {
                const ch = decodeAt(self.src, self.pos - 1);
                self.pos += ch.len - 1;
                break :blk .{ .char = ch.cp };
            },
        };
    }

    fn parseQuantifiers(self: *Parser, atom: Node) Error!Node {
        var node = atom;
        var stacked: u32 = 0;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            var min: u32 = 0;
            var max: ?u32 = null;
            switch (c) {
                '*' => self.pos += 1,
                '+' => {
                    self.pos += 1;
                    min = 1;
                },
                '?' => {
                    self.pos += 1;
                    max = 1;
                },
                '{' => {
                    self.pos += 1;
                    const bounds = try self.parseInterval();
                    min = bounds.min;
                    max = bounds.max;
                },
                else => break,
            }
            if (node == .assert) return error.BadRepetition;
            stacked += 1;
            if (self.depth + stacked > max_nesting) return error.TooBig;
            var loop: ?u32 = null;
            if ((max == null or max.? != min) and nullable(node)) {
                loop = self.loops;
                self.loops += 1;
            }
            // Boxed first: assigning in one expression would alias `node`.
            const child = try self.box(node);
            node = .{ .repeat = .{ .child = child, .min = min, .max = max, .loop = loop } };
        }
        return node;
    }

    const Fetched = struct { value: i32, stop: u8 };

    /// Reads digits up to `}` or `,` the way glibc does: -1 when there are
    /// none, -2 when something else is in the way or the pattern ends (`stop`
    /// is then 0).
    fn fetchNumber(self: *Parser) Fetched {
        var num: i32 = -1;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            self.pos += 1;
            if (c == '}' or c == ',') return .{ .value = num, .stop = c };
            if (c < '0' or c > '9' or num == -2) {
                num = -2;
            } else {
                num = if (num == -1) c - '0' else @min(dup_max + 1, num * 10 + (c - '0'));
            }
        }
        return .{ .value = -2, .stop = 0 };
    }

    fn parseInterval(self: *Parser) Error!struct { min: u32, max: ?u32 } {
        var first = self.fetchNumber();
        if (first.value == -1) {
            // `{,n}` means `{0,n}`; `{}` is invalid.
            if (first.stop != ',') return error.BadInterval;
            first.value = 0;
        }
        var stop = first.stop;
        var last: i32 = -2;
        if (first.value != -2) {
            if (first.stop == '}') {
                last = first.value;
            } else if (first.stop == ',') {
                const second = self.fetchNumber();
                last = second.value;
                stop = second.stop;
            }
        }
        if (first.value == -2 or last == -2) return if (stop == 0) error.UnmatchedBrace else error.BadInterval;
        if ((last != -1 and first.value > last) or stop != '}') return error.BadInterval;
        if ((if (last == -1) first.value else last) > dup_max) return error.TooBig;
        return .{ .min = @intCast(first.value), .max = if (last == -1) null else @intCast(last) };
    }

    fn parseBracket(self: *Parser) Error!u32 {
        const s = self.src;
        self.pos += 1;
        var set = Set{ .ranges = &.{} };
        if (self.pos < s.len and s[self.pos] == '^') {
            set.negated = true;
            self.pos += 1;
        }
        var ranges: std.ArrayList(Range) = .empty;
        var first = true;
        while (true) {
            if (self.pos >= s.len) return error.UnmatchedBracket;
            if (s[self.pos] == ']' and !first) {
                self.pos += 1;
                break;
            }
            first = false;
            const lo = switch (try self.bracketElement()) {
                .class => |class| {
                    set.classes.insert(class);
                    if (self.rangeFollows()) return error.BadRange;
                    continue;
                },
                .char => |c| c,
            };
            if (!self.rangeFollows()) {
                try ranges.append(self.arena, .{ .lo = lo, .hi = lo });
                continue;
            }
            self.pos += 1;
            const hi = switch (try self.bracketElement()) {
                .class => return error.BadRange,
                .char => |c| c,
            };
            if (hi < lo) return error.BadRange;
            try ranges.append(self.arena, .{ .lo = lo, .hi = hi });
            // `[a-c-e]`: a range cannot start where another ended.
            if (self.rangeFollows()) return error.BadRange;
        }
        set.ranges = ranges.items;
        return self.addSet(set);
    }

    /// True at a `-` that forms a range rather than ending the expression.
    fn rangeFollows(self: *const Parser) bool {
        return self.pos + 1 < self.src.len and self.src[self.pos] == '-' and self.src[self.pos + 1] != ']';
    }

    const Element = union(enum) { char: u21, class: Class };

    /// One bracket-expression item: a character, `[:class:]`, or a
    /// single-character `[.c.]` or `[=c=]`. Backslash is literal here.
    fn bracketElement(self: *Parser) Error!Element {
        const s = self.src;
        if (s[self.pos] == '[' and self.pos + 1 < s.len and std.mem.indexOfScalar(u8, ":.=", s[self.pos + 1]) != null) {
            const kind = s[self.pos + 1];
            const close = [2]u8{ kind, ']' };
            const end = std.mem.indexOfPos(u8, s, self.pos + 2, &close) orelse return error.UnmatchedBracket;
            const name = s[self.pos + 2 .. end];
            self.pos = end + 2;
            if (kind == ':') {
                for (class_names) |entry| {
                    if (std.mem.eql(u8, name, entry[0])) return .{ .class = entry[1] };
                }
                return error.BadClass;
            }
            if (name.len == 0) return error.BadCollation;
            const ch = decodeAt(name, 0);
            if (ch.len != name.len) return error.BadCollation;
            return .{ .char = ch.cp };
        }
        const ch = decodeAt(s, self.pos);
        self.pos += ch.len;
        return .{ .char = ch.cp };
    }

    fn addSet(self: *Parser, set: Set) Error!u32 {
        try self.sets.append(self.arena, set);
        return @intCast(self.sets.items.len - 1);
    }

    fn box(self: *Parser, node: Node) Error!*const Node {
        const ptr = try self.arena.create(Node);
        ptr.* = node;
        return ptr;
    }
};
