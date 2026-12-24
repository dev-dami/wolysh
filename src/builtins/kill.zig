//! `kill`: sends signals and lists their names.

const std = @import("std");
const os = @import("../base/os.zig");
const sys = @import("../base/sys.zig");
const shellmod = @import("../shell/shell.zig");
const proc = @import("../base/proc.zig");
const builtins = @import("../exec/builtin.zig");
const job_wait = @import("job_wait.zig");

const linux = os.linux;
const Shell = shellmod.Shell;
const Ctx = builtins.Ctx;

const resolveJob = job_wait.resolveJob;
const exitsCollected = job_wait.exitsCollected;

const kill_usage = "wsh: kill: usage: kill [-s sigspec | -n signum | -sigspec] pid | jobspec ... or kill -l [sigspec]\n";

/// `kill [-s SIG | -n NUM | -SIG] TARGET...` and `kill -l|-L [SIG...]`. One
/// signal option ends option parsing, so `kill -9 -123` signals group 123.
/// Succeeds when at least one signal was delivered, as in bash.
pub fn builtinKill(ctx: Ctx) u8 {
    var sig: u32 = @intFromEnum(linux.SIG.TERM);
    var index: usize = 1;
    if (index < ctx.argv.len) {
        const arg = ctx.argv[index];
        if (std.mem.eql(u8, arg, "-l") or std.mem.eql(u8, arg, "-L")) return listSignals(ctx, ctx.argv[index + 1 ..]);
        if (std.mem.eql(u8, arg, "--")) {
            index += 1;
        } else if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "-n")) {
            const spec = ctx.arg(index + 1) orelse {
                ctx.errFmt("wsh: kill: {s}: option requires an argument\n", .{arg});
                return 1;
            };
            sig = signalNumber(spec) orelse return invalidSignal(ctx, spec);
            index += 2;
        } else if (arg.len >= 2 and arg[0] == '-') {
            sig = signalNumber(arg[1..]) orelse return invalidSignal(ctx, arg[1..]);
            index += 1;
            if (ctx.arg(index)) |next| {
                if (std.mem.eql(u8, next, "--")) index += 1;
            }
        }
    }

    if (index >= ctx.argv.len) {
        ctx.err(kill_usage);
        return 2;
    }

    var delivered = false;
    // Nothing is reaped or dropped first: with `-c` a job reaped earlier is
    // gone already (`(exit 3) & sleep 0.1; kill %1` fails), while one reaped
    // during `wait -n %1` is still there for `kill %2`, as in Bash.
    for (ctx.argv[index..]) |target| {
        if (target.len != 0 and target[0] == '%') {
            const job = resolveJob(ctx, target) orelse {
                ctx.errFmt("wsh: kill: {s}: no such job\n", .{target});
                continue;
            };
            // Bash's `kill_pid` marks the job unreported, so a script's
            // `jobs; kill %1; jobs` lists a finished job twice.
            job.notified = false;
            const err = proc.sendSignal(-job.pgid, sig);
            // A job whose exits were collected but not yet applied is, to
            // Bash, still in the table with its processes; signalling it
            // succeeds there, as it did while they were zombies. Without job
            // control Bash signals only the processes still running, so a
            // finished job succeeds too.
            const gone = exitsCollected(job) or (job.state == .done and !ctx.sh.job_control);
            if (err == .SUCCESS or (err == .SRCH and gone)) {
                delivered = true;
            } else {
                ctx.errFmt("wsh: kill: {s}: {s}\n", .{ target, proc.errorText(err) });
            }
            continue;
        }
        const pid = std.fmt.parseInt(i32, target, 10) catch {
            ctx.errFmt("wsh: kill: `{s}': not a pid or valid job spec\n", .{target});
            continue;
        };
        // Bash reaps a finished background child in its SIGCHLD handler, so
        // `kill -0 $!` stops succeeding once it exits. Take the kernel's
        // status of finished children here (the job and its status stay), or
        // a builtin-only `until ! kill -0 $!` loop would see a zombie forever.
        ctx.sh.collectExits();
        const err = proc.sendSignal(pid, sig);
        if (err == .SUCCESS) {
            delivered = true;
        } else {
            ctx.errFmt("wsh: kill: ({d}) - {s}\n", .{ pid, proc.errorText(err) });
        }
    }
    return if (delivered) 0 else 1;
}

fn invalidSignal(ctx: Ctx, spec: []const u8) u8 {
    ctx.errFmt("wsh: kill: {s}: invalid signal specification\n", .{spec});
    return 1;
}

/// `kill -l`: every signal as bash lays it out, five to a line. With
/// operands, a number (or an exit status above 128) prints its name and a
/// name prints its number.
fn listSignals(ctx: Ctx, specs: []const []const u8) u8 {
    if (specs.len == 0) {
        var out = sys.StringBuilder.init(ctx.sh.gpa);
        defer out.deinit();
        var column: usize = 0;
        var n: u32 = 1;
        while (n <= Shell.max_signal) : (n += 1) {
            const name = signalLabel(n) orelse continue;
            out.print("{d: >2}) SIG{s}", .{ n, name }) catch return 1;
            column += 1;
            out.append(if (column % 5 == 0) "\n" else "\t") catch return 1;
        }
        if (column % 5 != 0) out.append("\n") catch return 1;
        ctx.out(out.items());
        return 0;
    }
    var status: u8 = 0;
    for (specs) |spec| {
        if (std.fmt.parseInt(u32, spec, 10)) |number| {
            if (number == 0) {
                ctx.out("EXIT\n");
                continue;
            }
            if (signalLabel(if (number > 128) number - 128 else number)) |name| {
                ctx.outFmt("{s}\n", .{name});
                continue;
            }
        } else |_| {
            if (signalNumber(spec)) |n| {
                ctx.outFmt("{d}\n", .{n});
                continue;
            }
        }
        _ = invalidSignal(ctx, spec);
        status = 1;
    }
    return status;
}

/// `KILL`, `SIGKILL`, `kill`, `9`, `RTMIN+1`: a signal number, 0 included.
fn signalNumber(spec: []const u8) ?u32 {
    if (spec.len != 0 and std.ascii.isDigit(spec[0])) {
        const n = std.fmt.parseInt(u32, spec, 10) catch return null;
        return if (n <= Shell.max_signal) n else null;
    }
    var upper_buf: [16]u8 = undefined;
    if (spec.len > upper_buf.len) return null;
    const upper = std.ascii.upperString(&upper_buf, spec);
    const wanted = if (std.mem.startsWith(u8, upper, "SIG")) upper[3..] else upper;
    var n: u32 = 1;
    while (n <= Shell.max_signal) : (n += 1) {
        const name = signalLabel(n) orelse continue;
        if (std.mem.eql(u8, name, wanted)) return n;
    }
    return null;
}

/// The name of signal `n` without the `SIG` prefix. Null for a number that
/// has none and for anything out of range.
fn signalLabel(n: u32) ?[]const u8 {
    if (n >= os.signal_names.len or os.signal_names[n].len == 0) return null;
    return os.signal_names[n];
}
