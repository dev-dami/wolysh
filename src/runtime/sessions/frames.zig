//! What crosses the relay: typed input, screen sizes, and output kept for later.

const std = @import("std");
const sys = @import("../../base/sys.zig");

const testing = std.testing;

// --- attached input ------------------------------------------------------------

/// Input from an attached client is framed, so a resize can travel with the
/// keystrokes: a kind byte, a 4-byte little-endian length, then the data.
const InputKind = enum(u8) { bytes = 0, resize = 1, _ };

pub fn sendInput(fd: i32, kind: InputKind, data: []const u8) bool {
    var head: [5]u8 = undefined;
    head[0] = @intFromEnum(kind);
    std.mem.writeInt(u32, head[1..5], @intCast(data.len), .little);
    return sys.writeAll(fd, &head) == .ok and sys.writeAll(fd, data) == .ok;
}

/// A resize carries rows then columns, two bytes each.
pub fn sendSize(fd: i32, size: sys.WinSize) bool {
    var data: [4]u8 = undefined;
    std.mem.writeInt(u16, data[0..2], size.rows, .little);
    std.mem.writeInt(u16, data[2..4], size.cols, .little);
    return sendInput(fd, .resize, &data);
}

/// Splits the framed input stream back into keystrokes and resizes, however
/// the reads cut it.
pub const InputParser = struct {
    head: [5]u8 = undefined,
    head_len: usize = 0,
    remaining: usize = 0,
    size: [4]u8 = undefined,
    size_len: usize = 0,

    const Event = union(enum) { bytes: []const u8, resize: sys.WinSize };

    /// The next event in `input`, which it advances. Null once `input` is
    /// used up; a partial frame waits for the next call.
    pub fn next(self: *InputParser, input: *[]const u8) ?Event {
        while (input.len != 0) {
            if (self.head_len < self.head.len) {
                const take = @min(self.head.len - self.head_len, input.len);
                @memcpy(self.head[self.head_len..][0..take], input.*[0..take]);
                self.head_len += take;
                input.* = input.*[take..];
                if (self.head_len < self.head.len) return null;
                self.remaining = std.mem.readInt(u32, self.head[1..5], .little);
                self.size_len = 0;
                if (self.remaining == 0) self.head_len = 0;
                continue;
            }
            const take = @min(self.remaining, input.len);
            const chunk = input.*[0..take];
            input.* = input.*[take..];
            self.remaining -= take;
            const kind: InputKind = @enumFromInt(self.head[0]);
            if (self.remaining == 0) self.head_len = 0;
            switch (kind) {
                .bytes => return .{ .bytes = chunk },
                .resize => {
                    const room = @min(chunk.len, self.size.len - self.size_len);
                    @memcpy(self.size[self.size_len..][0..room], chunk[0..room]);
                    self.size_len += room;
                    if (self.remaining == 0 and self.size_len == self.size.len) return .{ .resize = .{
                        .rows = std.mem.readInt(u16, self.size[0..2], .little),
                        .cols = std.mem.readInt(u16, self.size[2..4], .little),
                    } };
                },
                // Unknown kinds from a newer client are skipped.
                _ => {},
            }
        }
        return null;
    }
};

/// The last 64 KiB of terminal output, replayed to a client that attaches,
/// so it sees what happened while nobody watched.
pub const Ring = struct {
    data: [capacity]u8 = undefined,
    start: usize = 0,
    len: usize = 0,

    const capacity = 64 * 1024;

    pub fn append(self: *Ring, bytes: []const u8) void {
        var rest = if (bytes.len > capacity) bytes[bytes.len - capacity ..] else bytes;
        while (rest.len != 0) {
            const end = (self.start + self.len) % capacity;
            const n = @min(rest.len, capacity - end);
            @memcpy(self.data[end..][0..n], rest[0..n]);
            rest = rest[n..];
            self.len += n;
            if (self.len > capacity) {
                self.start = (self.start + self.len - capacity) % capacity;
                self.len = capacity;
            }
        }
    }

    /// The buffered bytes, oldest first, in at most two pieces.
    pub fn pieces(self: *const Ring) [2][]const u8 {
        const first_len = @min(self.len, capacity - self.start);
        return .{ self.data[self.start..][0..first_len], self.data[0 .. self.len - first_len] };
    }
};

// --- the session host ----------------------------------------------------------

/// Bytes waiting for a descriptor that cannot take them yet.
pub const Backlog = struct {
    bytes: std.ArrayList(u8) = .empty,
    start: usize = 0,

    pub fn len(self: *const Backlog) usize {
        return self.bytes.items.len - self.start;
    }

    pub fn pending(self: *const Backlog) []const u8 {
        return self.bytes.items[self.start..];
    }

    pub fn push(self: *Backlog, gpa: std.mem.Allocator, data: []const u8) !void {
        try self.bytes.appendSlice(gpa, data);
    }

    /// Forgets the first `n` pending bytes, compacting now and then so the
    /// buffer does not grow without bound.
    pub fn consume(self: *Backlog, n: usize) void {
        self.start += n;
        if (self.start == self.bytes.items.len) return self.clear();
        if (self.start >= 64 * 1024 and self.start * 2 >= self.bytes.items.len) {
            const rest = self.bytes.items.len - self.start;
            std.mem.copyForwards(u8, self.bytes.items[0..rest], self.bytes.items[self.start..]);
            self.bytes.shrinkRetainingCapacity(rest);
            self.start = 0;
        }
    }

    pub fn clear(self: *Backlog) void {
        self.bytes.clearRetainingCapacity();
        self.start = 0;
    }
};

test "framed input survives any split" {
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(testing.allocator);
    const frames = [_]struct { InputKind, []const u8 }{
        .{ .bytes, "ls -l\r" },
        .{ .resize, &.{ 40, 0, 132, 0 } },
        .{ @enumFromInt(9), "ignored" },
        .{ .bytes, "" },
        .{ .bytes, "x" },
    };
    for (frames) |frame| {
        try stream.append(testing.allocator, @intFromEnum(frame[0]));
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(frame[1].len), .little);
        try stream.appendSlice(testing.allocator, &len);
        try stream.appendSlice(testing.allocator, frame[1]);
    }
    for ([_]usize{ 1, 2, 3, 7, stream.items.len }) |step| {
        var parser = InputParser{};
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        var sizes: usize = 0;
        var offset: usize = 0;
        while (offset < stream.items.len) : (offset += step) {
            var rest: []const u8 = stream.items[offset..@min(offset + step, stream.items.len)];
            while (parser.next(&rest)) |event| switch (event) {
                .bytes => |bytes| try text.appendSlice(testing.allocator, bytes),
                .resize => |size| {
                    try testing.expectEqual(@as(u16, 40), size.rows);
                    try testing.expectEqual(@as(u16, 132), size.cols);
                    sizes += 1;
                },
            };
        }
        try testing.expectEqualStrings("ls -l\rx", text.items);
        try testing.expectEqual(@as(usize, 1), sizes);
    }
}

test "the replay buffer keeps the newest 64 KiB" {
    var ring = Ring{};
    ring.append("hello ");
    ring.append("world");
    var parts = ring.pieces();
    try testing.expectEqualStrings("hello world", parts[0]);
    try testing.expectEqual(@as(usize, 0), parts[1].len);

    const block = [_]u8{'a'} ** 40_000 ++ [_]u8{'b'} ** 40_000;
    ring.append(&block);
    parts = ring.pieces();
    try testing.expectEqual(@as(usize, Ring.capacity), parts[0].len + parts[1].len);
    const last = if (parts[1].len != 0) parts[1] else parts[0];
    try testing.expectEqual(@as(u8, 'b'), last[last.len - 1]);
    try testing.expectEqual(@as(u8, 'a'), parts[0][0]);
    // The 'a's that survive are the newest ones: 64 KiB minus 40 000 'b's.
    try testing.expectEqual(Ring.capacity - 40_000, std.mem.count(u8, parts[0], "a") + std.mem.count(u8, parts[1], "a"));
}

test "a backlog hands out what is pending and compacts" {
    var backlog = Backlog{};
    defer backlog.bytes.deinit(testing.allocator);
    try backlog.push(testing.allocator, "hello ");
    try backlog.push(testing.allocator, "world");
    backlog.consume(6);
    try testing.expectEqualStrings("world", backlog.pending());
    backlog.consume(5);
    try testing.expectEqual(@as(usize, 0), backlog.len());

    const block = [_]u8{'z'} ** (100 * 1024);
    try backlog.push(testing.allocator, &block);
    try backlog.push(testing.allocator, "end");
    backlog.consume(block.len - 1);
    try testing.expectEqualStrings("zend", backlog.pending());
    // Compacted: the consumed part is gone from the buffer.
    try testing.expectEqual(@as(usize, 0), backlog.start);
}
