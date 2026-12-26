//! Sorting, compiled once.
//!
//! `std.mem.sort` is a block sort that compiles to about 25 KB of code for
//! every element type and comparison it is given, and that was a tenth of the
//! whole program. Everything here shares two instances of the far smaller
//! `std.sort.pdq`.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Sorts strings in byte order. Equal strings are the same bytes, so nobody
/// can tell that the sort is not stable, and the prefix they all share (the
/// directory of a glob's matches) need not be compared again.
pub noinline fn strings(items: [][]const u8) void {
    if (items.len < 2) return;
    var shared = items[0].len;
    for (items[1..]) |item| {
        const n = @min(shared, item.len);
        var i: usize = 0;
        while (i < n and item[i] == items[0][i]) i += 1;
        shared = i;
        if (shared == 0) break;
    }
    std.sort.pdq([]const u8, items, shared, struct {
        fn less(skip: usize, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a[skip..], b[skip..]);
        }
    }.less);
}

/// Sorts anything else, keeping the order of equal items. `gpa` holds a copy
/// while it sorts; without the memory for one it sorts in place, slowly.
pub fn stable(comptime T: type, gpa: Allocator, items: []T, comptime lessThan: fn (T, T) bool) void {
    sortCopy(T, gpa, items, lessThan) catch std.sort.insertion(T, items, {}, struct {
        fn less(_: void, a: T, b: T) bool {
            return lessThan(a, b);
        }
    }.less);
}

fn sortCopy(comptime T: type, gpa: Allocator, items: []T, comptime lessThan: fn (T, T) bool) Allocator.Error!void {
    const from = try gpa.dupe(T, items);
    defer gpa.free(from);
    const order = try gpa.alloc(*const anyopaque, items.len);
    defer gpa.free(order);
    for (from, order) |*item, *slot| slot.* = item;
    const typed = struct {
        fn of(item: *const anyopaque) *const T {
            return @ptrCast(@alignCast(item));
        }
        fn less(a: *const anyopaque, b: *const anyopaque) bool {
            return lessThan(of(a).*, of(b).*);
        }
    };
    sortPointers(order, typed.less);
    for (items, order) |*item, slot| item.* = typed.of(slot).*;
}

const Less = *const fn (*const anyopaque, *const anyopaque) bool;

/// The pointers start in address order, so the address breaks a tie the way a
/// stable sort would.
noinline fn sortPointers(order: []*const anyopaque, less: Less) void {
    std.sort.pdq(*const anyopaque, order, less, struct {
        fn before(is_less: Less, a: *const anyopaque, b: *const anyopaque) bool {
            if (is_less(a, b)) return true;
            return @intFromPtr(a) < @intFromPtr(b) and !is_less(b, a);
        }
    }.before);
}

const testing = std.testing;

test "strings sort in byte order" {
    var items = [_][]const u8{ "b", "a10", "", "B", "a", "\xc3\xa9", "a1", "b" };
    strings(&items);
    const want = [_][]const u8{ "", "B", "a", "a1", "a10", "b", "b", "\xc3\xa9" };
    for (want, items) |w, got| try testing.expectEqualStrings(w, got);
}

test "sorting skips the shared prefix and keeps byte order" {
    var items = [_][]const u8{ "dir/b", "dir/a.txt", "dir/a", "dir/", "dir/B", "dir/\xff" };
    strings(&items);
    const want = [_][]const u8{ "dir/", "dir/B", "dir/a", "dir/a.txt", "dir/b", "dir/\xff" };
    for (want, items) |w, g| try testing.expectEqualStrings(w, g);
    var one = [_][]const u8{"x"};
    strings(&one);
    var same = [_][]const u8{ "ab", "ab" };
    strings(&same);
    try testing.expectEqualStrings("ab", same[1]);
}

test "stable keeps the order of equal items, also without memory" {
    const Item = struct { key: u8, at: u16 };
    // 0 and 1 allocations: neither copy, then only the first, can be made.
    for ([_]usize{ 0, 1, 2 }) |allowed| {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = allowed });
        // Well past pdq's insertion sort, which would be stable by itself.
        var items: [500]Item = undefined;
        for (&items, 0..) |*item, i| item.* = .{ .key = @intCast(i * 7 % 5), .at = @intCast(i) };
        stable(Item, failing.allocator(), &items, struct {
            fn less(a: Item, b: Item) bool {
                return a.key < b.key;
            }
        }.less);
        try testing.expectEqual(allowed < 2, failing.has_induced_failure);
        for (items[0 .. items.len - 1], items[1..]) |a, b| {
            try testing.expect(a.key < b.key or (a.key == b.key and a.at < b.at));
        }
    }
}
