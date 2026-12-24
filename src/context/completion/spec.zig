//! Completion specifications: what `complete` registered for each command.

const std = @import("std");

pub const Actions = struct {
    alias: bool = false,
    arrayvar: bool = false,
    binding: bool = false,
    disabled: bool = false,
    enabled: bool = false,
    helptopic: bool = false,
    service: bool = false,
    setopt: bool = false,
    shopt: bool = false,
    builtin: bool = false,
    command: bool = false,
    directory: bool = false,
    @"export": bool = false,
    file: bool = false,
    function: bool = false,
    group: bool = false,
    hostname: bool = false,
    job: bool = false,
    keyword: bool = false,
    running: bool = false,
    signal: bool = false,
    stopped: bool = false,
    user: bool = false,
    variable: bool = false,
};

pub const Options = struct {
    bashdefault: bool = false,
    default: bool = false,
    dirnames: bool = false,
    filenames: bool = false,
    noquote: bool = false,
    nosort: bool = false,
    nospace: bool = false,
    plusdirs: bool = false,
};

pub const Spec = struct {
    actions: Actions = .{},
    options: Options = .{},
    glob: ?[]const u8 = null,
    words: ?[]const u8 = null,
    prefix: ?[]const u8 = null,
    suffix: ?[]const u8 = null,
    filter: ?[]const u8 = null,
    command: ?[]const u8 = null,
    function: ?[]const u8 = null,
};

/// Action letters in the order `complete -p` prints them.
pub const action_letters = [_]struct { u8, []const u8 }{
    .{ 'a', "alias" },   .{ 'b', "builtin" }, .{ 'c', "command" }, .{ 'd', "directory" },
    .{ 'e', "export" },  .{ 'f', "file" },    .{ 'g', "group" },   .{ 'j', "job" },
    .{ 'k', "keyword" }, .{ 's', "service" }, .{ 'u', "user" },    .{ 'v', "variable" },
};

/// Actions that only have a long `-A` name.
pub const long_actions = [_][]const u8{ "arrayvar", "binding", "disabled", "enabled", "function", "helptopic", "hostname", "running", "setopt", "shopt", "signal", "stopped" };

pub const option_names = [_][]const u8{ "bashdefault", "default", "dirnames", "filenames", "noquote", "nosort", "nospace", "plusdirs" };

pub fn setAction(actions: *Actions, name: []const u8) bool {
    inline for (std.meta.fields(Actions)) |field| {
        if (std.mem.eql(u8, field.name, name)) {
            @field(actions, field.name) = true;
            return true;
        }
    }
    return false;
}

pub fn hasAction(actions: Actions, name: []const u8) bool {
    inline for (std.meta.fields(Actions)) |field| {
        if (std.mem.eql(u8, field.name, name)) return @field(actions, field.name);
    }
    return false;
}

pub fn setOption(options: *Options, name: []const u8) bool {
    inline for (std.meta.fields(Options)) |field| {
        if (std.mem.eql(u8, field.name, name)) {
            @field(options, field.name) = true;
            return true;
        }
    }
    return false;
}

pub fn clearOption(options: *Options, name: []const u8) bool {
    inline for (std.meta.fields(Options)) |field| {
        if (std.mem.eql(u8, field.name, name)) {
            @field(options, field.name) = false;
            return true;
        }
    }
    return false;
}

/// The options of the specification being completed with, while a completion
/// function runs; `compopt` without a command name edits them.
pub var active_options: ?*Options = null;

pub fn hasOption(options: Options, name: []const u8) bool {
    inline for (std.meta.fields(Options)) |field| {
        if (std.mem.eql(u8, field.name, name)) return @field(options, field.name);
    }
    return false;
}

// --- registry -------------------------------------------------------------------

/// Specifications by command name, in definition order. Process-wide, like
/// the shell's other interactive state; strings are owned by `gpa`.
pub var registry: std.StringArrayHashMapUnmanaged(Spec) = .empty;
var registry_gpa: ?std.mem.Allocator = null;

pub fn lookup(name: []const u8) ?Spec {
    return registry.get(name);
}

fn ownSpec(gpa: std.mem.Allocator, spec: Spec) !Spec {
    var owned = spec;
    inline for (.{ "glob", "words", "prefix", "suffix", "filter", "command", "function" }) |name| {
        if (@field(spec, name)) |text| @field(owned, name) = try gpa.dupe(u8, text);
    }
    return owned;
}

fn freeSpec(gpa: std.mem.Allocator, spec: Spec) void {
    inline for (.{ "glob", "words", "prefix", "suffix", "filter", "command", "function" }) |name| {
        if (@field(spec, name)) |text| gpa.free(text);
    }
}

pub fn define(gpa: std.mem.Allocator, name: []const u8, spec: Spec) !void {
    if (registry_gpa == null) registry_gpa = gpa;
    const owner = registry_gpa.?;
    const owned = try ownSpec(owner, spec);
    errdefer freeSpec(owner, owned);
    const gop = try registry.getOrPut(owner, name);
    if (gop.found_existing) {
        freeSpec(owner, gop.value_ptr.*);
    } else {
        gop.key_ptr.* = owner.dupe(u8, name) catch |err| {
            _ = registry.orderedRemove(name);
            return err;
        };
    }
    gop.value_ptr.* = owned;
}

pub fn remove(name: []const u8) bool {
    const owner = registry_gpa orelse return false;
    const index = registry.getIndex(name) orelse return false;
    const key = registry.keys()[index];
    freeSpec(owner, registry.values()[index]);
    registry.orderedRemoveAt(index);
    owner.free(key);
    return true;
}

/// Drops every specification.
pub fn reset() void {
    const owner = registry_gpa orelse return;
    for (registry.keys(), registry.values()) |key, spec| {
        owner.free(key);
        freeSpec(owner, spec);
    }
    registry.deinit(owner);
    registry = .empty;
    registry_gpa = null;
}
