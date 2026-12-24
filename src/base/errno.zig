//! What to print for a failed system call.

const linux = @import("../os.zig").linux;

/// The text bash prints for the errors a redirection can hit.
/// `proc.errorText` words some of them differently, so the two stay apart.
pub fn errnoText(err: linux.E) []const u8 {
    return switch (err) {
        .NOENT => "No such file or directory",
        .ACCES => "Permission denied",
        .ISDIR => "Is a directory",
        .NOTDIR => "Not a directory",
        .BADF => "Bad file descriptor",
        .EXIST => "File exists",
        .MFILE, .NFILE => "Too many open files",
        .ROFS => "Read-only file system",
        .NOSPC => "No space left on device",
        .LOOP => "Too many levels of symbolic links",
        .NAMETOOLONG => "File name too long",
        .PERM => "Operation not permitted",
        .TXTBSY => "Text file busy",
        .NXIO => "No such device or address",
        .NODEV => "No such device",
        else => "cannot open file",
    };
}
