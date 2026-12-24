//! The environment that commands inherit.

const std = @import("std");
const special_vars = @import("../special_vars.zig");
const shell = @import("../shell.zig");

const Shell = shell.Shell;

pub fn noteCommand(self: *Shell, words: []const []const u8) void {
    var len: usize = 0;
    for (words, 0..) |word, index| {
        if (index != 0 and len < self.command_text.len) {
            self.command_text[len] = ' ';
            len += 1;
        }
        const n = @min(word.len, self.command_text.len - len);
        @memcpy(self.command_text[len..][0..n], word[0..n]);
        len += n;
    }
    self.command_len = len;
}

/// This shell's own executable, for running scripts that have no `#!`
/// line; `/bin/sh` if it cannot be found.
pub fn shellExecutable(self: *const Shell) []const u8 {
    return switch (special_vars.get(self, "BASH") orelse return "/bin/sh") {
        .string => |path| path,
        else => "/bin/sh",
    };
}

pub fn getEnv(self: *const Shell, name: []const u8) ?[]const u8 {
    return self.env.get(self.deref(name));
}

pub fn setEnv(self: *Shell, name_in: []const u8, val: []const u8) !void {
    const name = self.deref(name_in);
    const owned_val = try self.gpa.dupe(u8, val);
    errdefer self.gpa.free(owned_val);
    const gop = try self.env.getOrPut(name);
    if (gop.found_existing) {
        self.gpa.free(gop.value_ptr.*);
    } else {
        gop.key_ptr.* = try self.gpa.dupe(u8, name);
    }
    gop.value_ptr.* = owned_val;
}

pub fn unsetEnv(self: *Shell, name_in: []const u8) bool {
    const name = self.deref(name_in);
    if (self.env.fetchRemove(name)) |kv| {
        self.gpa.free(kv.key);
        self.gpa.free(kv.value);
        return true;
    }
    return false;
}

pub fn pathEnv(self: *const Shell) []const u8 {
    return self.env.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin";
}

pub fn envNames(self: *const Shell, out: *std.ArrayList([]const u8)) !void {
    var it = self.env.iterator();
    while (it.next()) |entry| try out.append(self.gpa, entry.key_ptr.*);
}

/// Builds the `envp` array passed to children, including the functions
/// marked by `export -f`.
pub fn buildEnvp(self: *const Shell, arena: std.mem.Allocator) ![*:null]const ?[*:0]const u8 {
    const arr = try arena.alloc(?[*:0]const u8, self.env.count() + self.exported_funcs.count() + 1);
    var i: usize = 0;
    var it = self.env.iterator();
    while (it.next()) |entry| {
        const pair = try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{
            entry.key_ptr.*,
            entry.value_ptr.*,
        }, 0);
        arr[i] = pair.ptr;
        i += 1;
    }
    var fit = self.exported_funcs.keyIterator();
    while (fit.next()) |name| {
        // Bash's `() { body; }` form; functions without one are not exported.
        const body = (try self.exportForm(arena, name.*)) orelse continue;
        const pair = try std.fmt.allocPrintSentinel(arena, "BASH_FUNC_{s}%%={s}", .{ name.*, body }, 0);
        arr[i] = pair.ptr;
        i += 1;
    }
    arr[i] = null;
    return @ptrCast(arr.ptr);
}
