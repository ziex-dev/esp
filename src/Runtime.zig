/// The `std.Io` implementation: tasks, clocks and sleep on MicroZig's RTOS, sockets over lwIP
const Runtime = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const hal = @import("microzig").hal;
const c = @import("lwip").c;

const esp = @import("esp.zig");
const fs = @import("Runtime/fs.zig");
const net = @import("Runtime/net.zig");

gpa: Allocator,
cancel_protection: Io.CancelProtection = .unblocked,

pub fn init(gpa: Allocator) Runtime {
    return .{ .gpa = gpa };
}

pub fn io(self: *Runtime) Io {
    return .{ .userdata = self, .vtable = &vtable };
}

pub fn cwd() Io.Dir {
    return fs.root;
}

const vtable: Io.VTable = blk: {
    var vt = Io.failing.vtable.*;
    vt.async = &async;
    vt.concurrent = &concurrent;
    vt.await = &await;
    vt.cancel = &cancel;
    vt.groupAsync = &groupAsync;
    vt.groupConcurrent = &groupConcurrent;
    vt.groupAwait = &groupAwait;
    vt.groupCancel = &groupCancel;
    vt.recancel = &recancel;
    vt.swapCancelProtection = &swapCancelProtection;
    vt.checkCancel = &checkCancel;
    vt.futexWait = &futexWait;
    vt.futexWaitUncancelable = &futexWaitUncancelable;
    vt.futexWake = &futexWake;
    vt.operate = &operate;
    vt.batchAwaitAsync = &batchAwaitAsync;
    vt.batchAwaitConcurrent = &batchAwaitConcurrent;
    vt.batchCancel = &batchCancel;
    vt.now = &now;
    vt.clockResolution = &clockResolution;
    vt.sleep = &sleep;
    vt.random = &random;
    vt.randomSecure = &randomSecure;
    vt.netListenIp = &net.listen;
    vt.netAccept = &net.accept;
    vt.netClose = &net.close;
    vt.netShutdown = &net.shutdown;
    vt.fileIsTty = &isTerminal;
    vt.fileSupportsAnsiEscapeCodes = &isTerminal;
    vt.fileEnableAnsiEscapeCodes = &enableAnsiEscapeCodes;
    vt.fileWritePositional = &fileWritePositional;
    vt.fileReadPositional = &fs.fileReadPositional;
    vt.fileStat = &fs.fileStat;
    vt.fileLength = &fs.fileLength;
    vt.fileClose = &fs.fileClose;
    vt.fileSync = &fs.fileSync;
    vt.fileSetLength = &fs.fileSetLength;
    vt.fileSeekTo = &fs.fileSeekTo;
    vt.fileSeekBy = &fs.fileSeekBy;
    vt.dirOpenDir = &fs.dirOpenDir;
    vt.dirClose = &fs.dirClose;
    vt.dirCreateDir = &fs.dirCreateDir;
    vt.dirCreateDirPath = &fs.dirCreateDirPath;
    vt.dirCreateDirPathOpen = &fs.dirCreateDirPathOpen;
    vt.dirStat = &fs.dirStat;
    vt.dirStatFile = &fs.dirStatFile;
    vt.dirAccess = &fs.dirAccess;
    vt.dirCreateFile = &fs.dirCreateFile;
    vt.dirCreateFileAtomic = &fs.dirCreateFileAtomic;
    vt.dirOpenFile = &fs.dirOpenFile;
    vt.dirDeleteFile = &fs.dirDeleteFile;
    vt.dirDeleteDir = &fs.dirDeleteDir;
    vt.dirRename = &fs.dirRename;
    vt.dirRead = &fs.dirRead;
    vt.lockStderr = &lockStderr;
    vt.tryLockStderr = &tryLockStderr;
    vt.unlockStderr = &unlockStderr;
    break :blk vt;
};

fn from(userdata: ?*anyopaque) *Runtime {
    return @ptrCast(@alignCast(userdata.?));
}

// Tasks

/// A `concurrent` call, on a thread of its own.
const Task = struct {
    runtime: *Runtime,
    start: Start,
    context: []u8,
    context_alignment: std.mem.Alignment,
    result: []u8,
    result_alignment: std.mem.Alignment,
    done: u32 = 0,
    /// The group's previous task.
    next: ?*Task = null,

    const Start = union(enum) {
        future: *const fn (context: *const anyopaque, result: *anyopaque) void,
        group: struct { start: *const fn (context: *const anyopaque) void, group: *Io.Group },
    };

    fn create(
        runtime: *Runtime,
        start: Start,
        result_len: usize,
        result_alignment: std.mem.Alignment,
        context: []const u8,
        context_alignment: std.mem.Alignment,
    ) Io.ConcurrentError!*Task {
        const task = runtime.gpa.create(Task) catch return error.ConcurrencyUnavailable;
        task.* = .{
            .runtime = runtime,
            .start = start,
            .context = &.{},
            .context_alignment = context_alignment,
            .result = &.{},
            .result_alignment = result_alignment,
        };
        errdefer task.destroy();
        task.context = alignedAlloc(runtime.gpa, context.len, context_alignment) orelse return error.ConcurrencyUnavailable;
        task.result = alignedAlloc(runtime.gpa, result_len, result_alignment) orelse return error.ConcurrencyUnavailable;
        @memcpy(task.context, context);
        return task;
    }

    fn destroy(task: *Task) void {
        const gpa = task.runtime.gpa;
        if (task.context.len > 0) gpa.rawFree(task.context, task.context_alignment, @returnAddress());
        if (task.result.len > 0) gpa.rawFree(task.result, task.result_alignment, @returnAddress());
        gpa.destroy(task);
    }

    fn spawn(task: *Task) Io.ConcurrentError!void {
        if (c.sys_thread_new("io", &entry, task, @intCast(esp.options.task_stack_size), 2) == null) return error.ConcurrencyUnavailable;
    }

    fn entry(arg: ?*anyopaque) callconv(.c) void {
        const task: *Task = @ptrCast(@alignCast(arg.?));
        switch (task.start) {
            .future => |start| {
                start(task.context.ptr, task.result.ptr);
                @atomicStore(u32, &task.done, 1, .release);
            },
            .group => |g| {
                g.start(task.context.ptr);
                @atomicStore(u32, &task.done, 1, .release);
                // The group may free this task from here on.
                _ = @atomicRmw(u32, groupPending(g.group), .Sub, 1, .acq_rel);
            },
        }
    }

    fn alignedAlloc(gpa: Allocator, len: usize, alignment: std.mem.Alignment) ?[]u8 {
        if (len == 0) return &.{};
        const ptr = gpa.rawAlloc(len, alignment, @returnAddress()) orelse return null;
        return ptr[0..len];
    }
};

fn concurrent(
    userdata: ?*anyopaque,
    result_len: usize,
    result_alignment: std.mem.Alignment,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
) Io.ConcurrentError!*Io.AnyFuture {
    const task = try Task.create(from(userdata), .{ .future = start }, result_len, result_alignment, context, context_alignment);
    errdefer task.destroy();
    try task.spawn();
    return @ptrCast(task);
}

/// Inline: a thread per `async` costs a whole stack.
fn async(
    _: ?*anyopaque,
    result: []u8,
    _: std.mem.Alignment,
    context: []const u8,
    _: std.mem.Alignment,
    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
) ?*Io.AnyFuture {
    start(context.ptr, result.ptr);
    return null;
}

fn await(userdata: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, _: std.mem.Alignment) void {
    const task: *Task = @ptrCast(@alignCast(any_future));
    while (@atomicLoad(u32, &task.done, .acquire) == 0) futexWaitUncancelable(userdata, &task.done, 0);
    @memcpy(result, task.result);
    task.destroy();
}

fn cancel(userdata: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, result_alignment: std.mem.Alignment) void {
    await(userdata, any_future, result, result_alignment);
}

/// `Group.state` counts the group's unfinished tasks; `Group.token` is its newest task.
fn groupPending(group: *Io.Group) *u32 {
    return @ptrCast(&group.state);
}

fn groupConcurrent(
    userdata: ?*anyopaque,
    group: *Io.Group,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque) void,
) Io.ConcurrentError!void {
    const task = try Task.create(from(userdata), .{ .group = .{ .start = start, .group = group } }, 0, .@"1", context, context_alignment);
    errdefer task.destroy();
    task.next = @ptrCast(@alignCast(group.token.raw));
    _ = @atomicRmw(u32, groupPending(group), .Add, 1, .acq_rel);
    errdefer _ = @atomicRmw(u32, groupPending(group), .Sub, 1, .acq_rel);
    try task.spawn();
    group.token.store(task, .release);
}

fn groupAsync(
    _: ?*anyopaque,
    _: *Io.Group,
    context: []const u8,
    _: std.mem.Alignment,
    start: *const fn (context: *const anyopaque) void,
) void {
    start(context.ptr);
}

fn groupAwait(userdata: ?*anyopaque, group: *Io.Group, token: *anyopaque) Io.Cancelable!void {
    groupCancel(userdata, group, token);
}

fn groupCancel(userdata: ?*anyopaque, group: *Io.Group, token: *anyopaque) void {
    const pending = groupPending(group);
    while (true) {
        const n = @atomicLoad(u32, pending, .acquire);
        if (n == 0) break;
        futexWaitUncancelable(userdata, pending, n);
    }
    var next: ?*Task = @ptrCast(@alignCast(token));
    while (next) |task| {
        next = task.next;
        task.destroy();
    }
    group.token.store(null, .release);
}

fn recancel(_: ?*anyopaque) void {}

fn swapCancelProtection(userdata: ?*anyopaque, new: Io.CancelProtection) Io.CancelProtection {
    const self = from(userdata);
    defer self.cancel_protection = new;
    return self.cancel_protection;
}

fn checkCancel(_: ?*anyopaque) Io.Cancelable!void {}

fn futexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, _: Io.Timeout) Io.Cancelable!void {
    futexWaitUncancelable(userdata, ptr, expected);
}

/// Polls: futex waits may return spuriously, so callers recheck.
fn futexWaitUncancelable(_: ?*anyopaque, ptr: *const u32, expected: u32) void {
    if (@atomicLoad(u32, ptr, .acquire) != expected) return;
    hal.rtos.sleep(poll_interval);
}

fn futexWake(_: ?*anyopaque, _: *const u32, _: u32) void {}

// Operations

fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
    return switch (operation) {
        .net_read => |o| .{ .net_read = net.read(o) },
        .net_write => |o| .{ .net_write = net.write(o) },
        .file_read_streaming => |o| .{ .file_read_streaming = fs.readStreaming(o) },
        .file_write_streaming => |o| .{ .file_write_streaming = if (o.file.handle == stderr_handle)
            writeStderr(o.header, o.data, o.splat)
        else
            fs.writeStreaming(o) },
        else => Io.failingOperate(userdata, operation),
    };
}

fn batchAwaitAsync(userdata: ?*anyopaque, batch: *Io.Batch) Io.Cancelable!void {
    while (batch.submitted.head != .none) try complete(userdata, batch, .none, batch.submitted.head);
}

/// Completes the operations that are ready, checking every millisecond until one is.
fn batchAwaitConcurrent(userdata: ?*anyopaque, batch: *Io.Batch, timeout: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
    const self = from(userdata);
    const deadline = timeout.toTimestamp(self.io());
    while (true) {
        var prev: Io.Operation.OptionalIndex = .none;
        var index = batch.submitted.head;
        while (index != .none) {
            const submission = batch.storage[index.toIndex()].submission;
            if (net.ready(submission.operation)) {
                try complete(userdata, batch, prev, index);
            } else prev = index;
            index = submission.node.next;
        }
        if (batch.completed.head != .none) return;
        if (deadline) |d| if (d.durationFromNow(self.io()).raw.nanoseconds <= 0) return error.Timeout;
        hal.rtos.sleep(poll_interval);
    }
}

/// Runs the submitted operation at `index`, after `prev`, and queues its result.
fn complete(userdata: ?*anyopaque, batch: *Io.Batch, prev: Io.Operation.OptionalIndex, index: Io.Operation.OptionalIndex) Io.Cancelable!void {
    const storage = &batch.storage[index.toIndex()];
    const submission = storage.submission;
    const result = try operate(userdata, submission.operation);
    switch (prev) {
        .none => batch.submitted.head = submission.node.next,
        else => batch.storage[prev.toIndex()].submission.node.next = submission.node.next,
    }
    if (submission.node.next == .none) batch.submitted.tail = prev;
    storage.* = .{ .completion = .{ .node = .{ .next = .none }, .result = result } };
    switch (batch.completed.tail) {
        .none => batch.completed.head = index,
        else => |tail| batch.storage[tail.toIndex()].completion.node.next = index,
    }
    batch.completed.tail = index;
}

fn batchCancel(_: ?*anyopaque, _: *Io.Batch) void {}

// Time and randomness

const poll_interval: hal.rtos.Duration = .from_ticks(1);

/// Every clock is time since boot, from the 64-bit system timer, so none wraps.
fn sinceBoot() Io.Timestamp {
    return .fromNanoseconds(@as(i96, hal.time.get_time_since_boot().to_us()) * std.time.ns_per_us);
}

fn now(_: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
    return switch (clock) {
        .real, .awake, .boot => sinceBoot(),
        .cpu_process, .cpu_thread => .zero,
    };
}

fn clockResolution(_: ?*anyopaque, clock: Io.Clock) Io.Clock.ResolutionError!Io.Duration {
    return switch (clock) {
        .real, .awake, .boot => .fromMicroseconds(1),
        .cpu_process, .cpu_thread => error.ClockUnavailable,
    };
}

/// Rounded up to whole RTOS ticks.
fn sleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
    const max_step = std.math.maxInt(u32);
    const d = timeout.toDurationFromNow(from(userdata).io()) orelse {
        while (true) hal.rtos.sleep(.from_ticks(max_step));
    };
    const us_per_tick = hal.rtos.Duration.us_per_tick;
    var ticks = std.math.divCeil(i64, @max(0, d.raw.toMicroseconds()), us_per_tick) catch unreachable;
    while (ticks > 0) {
        const step: u32 = @intCast(@min(ticks, max_step));
        hal.rtos.sleep(.from_ticks(step));
        ticks -= step;
    }
}

/// The hardware RNG, random once the radio is on.
fn random(_: ?*anyopaque, buffer: []u8) void {
    var i: usize = 0;
    while (i < buffer.len) : (i += 4) {
        const word: [4]u8 = @bitCast(hal.rng.random_u32());
        const n = @min(4, buffer.len - i);
        @memcpy(buffer[i..][0..n], word[0..n]);
    }
}

fn randomSecure(userdata: ?*anyopaque, buffer: []u8) Io.RandomSecureError!void {
    random(userdata, buffer);
}

// Stderr, on the USB serial port, or on UART0 under QEMU, which doesn't emulate the
// USB one.

const stderr_handle: Io.File.Handle = 2;

var stderr_buf: [256]u8 = undefined;
var stderr_writer: ?Io.File.Writer = null;

/// `std_options.logFn`: timestamped lines on stderr.
pub fn log(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const prefix = "[{d}.{d:0>6}] " ++ comptime level.asText() ++ switch (scope) {
        .default => ": ",
        else => " (" ++ @tagName(scope) ++ "): ",
    };
    const us: u64 = @intCast(sinceBoot().toMicroseconds());
    var buf: [128]u8 = undefined;
    var w: Io.Writer = .{ .buffer = &buf, .vtable = &.{ .drain = logDrain } };
    w.print(prefix ++ format ++ "\r\n", .{ us / std.time.us_per_s, us % std.time.us_per_s } ++ args) catch {};
    w.flush() catch {};
}

fn logDrain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
    _ = writeStderr(w.buffered(), &.{}, 0);
    w.end = 0;
    return writeStderr("", data, splat);
}

/// Drops output while no host reads the USB serial port: waiting on a full FIFO would
/// stall the caller for good.
fn serialWrite(_: void, bytes: []const u8) error{}!usize {
    if (esp.qemu) {
        hal.uart.write(0, bytes);
        return bytes.len;
    }
    const usb = hal.usb_serial_jtag;
    defer usb.tx_fifo_flush();
    for (bytes) |byte| {
        var spins: u32 = 0;
        while (usb.tx_fifo_full()) : (spins += 1) {
            if (spins == 50_000) return bytes.len;
            usb.tx_fifo_flush();
        }
        usb.tx_fifo_write(byte);
    }
    return bytes.len;
}

fn writeStderr(header: []const u8, data: []const []const u8, splat: usize) usize {
    return writeSplat(error{}, {}, serialWrite, header, data, splat) catch |err| switch (err) {};
}

fn fileWritePositional(userdata: ?*anyopaque, file: Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) Io.File.WritePositionalError!usize {
    if (file.handle == stderr_handle) return writeStderr(header, data, splat);
    return fs.fileWritePositional(userdata, file, header, data, splat, offset);
}

fn lockStderr(userdata: ?*anyopaque, mode: ?Io.Terminal.Mode) Io.Cancelable!Io.LockedStderr {
    if (stderr_writer == null) {
        const file: Io.File = .{ .handle = stderr_handle, .flags = .{ .nonblocking = false } };
        stderr_writer = .initStreaming(file, from(userdata).io(), &stderr_buf);
    }
    return .{ .file_writer = &stderr_writer.?, .terminal_mode = mode orelse .no_color };
}

fn tryLockStderr(userdata: ?*anyopaque, mode: ?Io.Terminal.Mode) Io.Cancelable!?Io.LockedStderr {
    return try lockStderr(userdata, mode);
}

fn unlockStderr(_: ?*anyopaque) void {
    if (stderr_writer) |*w| w.interface.flush() catch {};
}

fn isTerminal(_: ?*anyopaque, _: Io.File) Io.Cancelable!bool {
    return false;
}

fn enableAnsiEscapeCodes(_: ?*anyopaque, _: Io.File) Io.File.EnableAnsiEscapeCodesError!void {
    return error.NotTerminalDevice;
}

/// Writes `header`, then `data` with its last slice repeated `splat` times, as
/// `std.Io.Writer.VTable.drain` takes them. Stops at a short write.
pub fn writeSplat(
    comptime E: type,
    context: anytype,
    comptime writeFn: fn (@TypeOf(context), []const u8) E!usize,
    header: []const u8,
    data: []const []const u8,
    splat: usize,
) E!usize {
    var n = try writeFn(context, header);
    if (n < header.len or data.len == 0) return n;
    for (data[0 .. data.len - 1]) |bytes| {
        const written = try writeFn(context, bytes);
        n += written;
        if (written < bytes.len) return n;
    }
    const last = data[data.len - 1];
    for (0..splat) |_| {
        const written = try writeFn(context, last);
        n += written;
        if (written < last.len) return n;
    }
    return n;
}
