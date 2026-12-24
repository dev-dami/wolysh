//! Here-document delimiters and bodies.

const std = @import("std");
const sys = @import("../../base/sys.zig");
const parser = @import("../parser.zig");

const Error = parser.Error;
const Parser = parser.Parser;

pub const HereDocDelimiter = struct { text: []const u8, expand: bool };

/// `<<-`: leading tabs are removed from every body line.
pub fn stripLeadingTabs(arena: std.mem.Allocator, body: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, body, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.append(arena, '\n');
        first = false;
        try out.appendSlice(arena, std.mem.trimStart(u8, line, "\t"));
    }
    return out.toOwnedSlice(arena);
}

pub fn parseHereDocDelimiter(arena: std.mem.Allocator, raw: []const u8) Error!HereDocDelimiter {
    var text: std.ArrayList(u8) = .empty;
    var quote: u8 = 0;
    var expand = true;
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (c == '\\' and quote != '\'' and i + 1 < raw.len) {
            const next = raw[i + 1];
            if (next == '\n') {
                i += 2;
                continue;
            }
            if (quote != '"' or next == '$' or next == '`' or next == '"' or next == '\\') {
                expand = false;
                try text.append(arena, next);
                i += 2;
                continue;
            }
        }
        if (quote != 0) {
            if (c == quote) {
                quote = 0;
            } else {
                try text.append(arena, c);
            }
            i += 1;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            expand = false;
        } else {
            try text.append(arena, c);
        }
        i += 1;
    }
    if (quote != 0) return error.SyntaxError;
    return .{ .text = try text.toOwnedSlice(arena), .expand = expand };
}

/// Reads the bodies of every pending here-document, which start right
/// after the current newline token, and moves the lexer past them. A
/// failure is reported when the parse finishes.
pub fn readHereDocBodies(self: *Parser) void {
    if (self.heredoc_next >= self.pending_heredocs.items.len) return;
    self.consumePendingHereDocs() catch |err| {
        if (err == error.OutOfMemory) self.fail("out of memory") catch {};
        self.heredoc_failed = true;
        self.lex.pos = self.lex.src.len;
    };
}

pub fn consumePendingHereDocs(self: *Parser) Error!void {
    var cursor = self.lex.pos;
    var line = self.lex.line;
    // The lexer has already counted the newline that ends the opener.
    const opener_line = if (line > 1) line - 1 else line;
    for (self.pending_heredocs.items[self.heredoc_next..]) |redirect| {
        const body_start = cursor;
        var found = false;
        while (cursor <= self.lex.src.len) {
            const line_start = cursor;
            const line_end = std.mem.indexOfScalarPos(u8, self.lex.src, cursor, '\n') orelse self.lex.src.len;
            var current = self.lex.src[line_start..line_end];
            if (current.len > 0 and current[current.len - 1] == '\r') current = current[0 .. current.len - 1];
            const candidate = if (redirect.strip_tabs) std.mem.trimStart(u8, current, "\t") else current;
            if (std.mem.eql(u8, candidate, redirect.target)) {
                redirect.body = if (redirect.strip_tabs)
                    try stripLeadingTabs(self.arena, self.lex.src[body_start..line_start])
                else
                    self.lex.src[body_start..line_start];
                cursor = if (line_end < self.lex.src.len) line_end + 1 else line_end;
                if (line_end < self.lex.src.len) line += 1;
                found = true;
                break;
            }
            if (line_end == self.lex.src.len) break;
            cursor = line_end + 1;
            line += 1;
        }
        // Bash takes the rest of the input as the body, with a warning.
        if (!found) {
            var buf: [320]u8 = undefined;
            const warning = std.fmt.bufPrint(&buf, "wsh: warning: here-document at line {d} delimited by end-of-file (wanted `{s}')\n", .{ opener_line, redirect.target }) catch "wsh: warning: here-document delimited by end-of-file\n";
            sys.writeStr(2, warning);
            var rest = self.lex.src[body_start..];
            // Every body line ends in a newline, the last one included.
            if (rest.len > 0 and rest[rest.len - 1] != '\n') rest = try std.mem.concat(self.arena, u8, &.{ rest, "\n" });
            redirect.body = if (redirect.strip_tabs) try stripLeadingTabs(self.arena, rest) else rest;
            cursor = self.lex.src.len;
        }
    }

    self.lex.pos = cursor;
    self.lex.line = line;
    self.heredoc_next = self.pending_heredocs.items.len;
}
