//! Process engine: fork/exec, pipelines, process groups and waiting.

const signals = @import("proc/signals.zig");
const lookup = @import("proc/lookup.zig");
const wait = @import("proc/wait.zig");
const launch_mod = @import("proc/launch.zig");
const supervisor = @import("proc/supervisor.zig");

pub const recordEntryDispositions = signals.recordEntryDispositions;
pub const ignoredOnEntry = signals.ignoredOnEntry;
pub const installHandler = signals.installHandler;
pub const restoreHandler = signals.restoreHandler;
pub const startedDefault = signals.startedDefault;
pub const isUncatchable = signals.isUncatchable;
pub const signalFromName = signals.signalFromName;
pub const signalName = signals.signalName;
pub const interruptRaised = signals.interruptRaised;
pub const hangupPending = signals.hangupPending;
pub const shellSignals = signals.shellSignals;
pub const resetSignals = signals.resetSignals;
pub const ignoreTrappedChld = signals.ignoreTrappedChld;
pub const unignoreTrappedChld = signals.unignoreTrappedChld;
pub const signalProcess = signals.signalProcess;
pub const sendSignal = signals.sendSignal;
pub const signalGroup = signals.signalGroup;
pub const waitForForeground = signals.waitForForeground;
pub const probeProcess = signals.probeProcess;
pub const locate = lookup.locate;
pub const errorText = lookup.errorText;
pub const resolve = lookup.resolve;
pub const ExecFailure = lookup.ExecFailure;
pub const describeExecFailure = lookup.describeExecFailure;
pub const StatusKind = wait.StatusKind;
pub const Status = wait.Status;
pub const decode = wait.decode;
pub const countReaped = wait.countReaped;
pub const lateChildSignal = wait.lateChildSignal;
pub const takeReapedCount = wait.takeReapedCount;
pub const waitPid = wait.waitPid;
pub const waitOwnChild = wait.waitOwnChild;
pub const ChildEvent = wait.ChildEvent;
pub const waitAny = wait.waitAny;
pub const Error = launch_mod.Error;
pub const Stdio = launch_mod.Stdio;
pub const Exec = launch_mod.Exec;
pub const addScriptFallback = launch_mod.addScriptFallback;
pub const Stage = launch_mod.Stage;
pub const Redirection = launch_mod.Redirection;
pub const LaunchOptions = launch_mod.LaunchOptions;
pub const Launched = launch_mod.Launched;
pub const buildArgv = launch_mod.buildArgv;
pub const execReplace = launch_mod.execReplace;
pub const execInPlace = launch_mod.execInPlace;
pub const abortLaunch = launch_mod.abortLaunch;
pub const launch = launch_mod.launch;
pub const Detached = supervisor.Detached;
pub const launchSupervised = supervisor.launchSupervised;
pub const supervisorTrailer = supervisor.supervisorTrailer;

test {
    _ = @import("proc/signals.zig");
    _ = @import("proc/lookup.zig");
    _ = @import("proc/wait.zig");
    _ = @import("proc/launch.zig");
    _ = @import("proc/supervisor.zig");
}
