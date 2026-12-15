//! lwIP's `sys_arch` port on MicroZig's RTOS.
const std = @import("std");
const hal = @import("microzig").hal;
const rtos = hal.rtos;
const c = @import("lwip").c;

const esp = @import("../esp.zig");
const gpa = esp.allocator;

const Mailbox = rtos.Queue(?*anyopaque);

var core_mutex: rtos.Mutex = .{};

fn cast(comptime T: type, ptr: ?*anyopaque) *T {
    return @ptrCast(@alignCast(ptr.?));
}

fn timeout(ms: u32) rtos.Timeout {
    return if (ms != 0) .{ .after = .from_ms(ms) } else .never;
}

fn msSince(start: anytype) u32 {
    return @intCast(hal.time.get_time_since_boot().diff(start).to_us() / std.time.us_per_ms);
}

export fn lwip_lock_core_mutex() void {
    core_mutex.lock();
}

export fn lwip_unlock_core_mutex() void {
    core_mutex.unlock();
}

export fn lwip_assert_core_locked() void {
    if (c.lock_tcpip_core == null) return;
    std.debug.assert(cast(rtos.Mutex, c.lock_tcpip_core).locked != null);
}

export fn lwip_rand() u32 {
    return hal.rng.random_u32();
}

export fn lwip_assert(msg: [*c]const u8, file: [*c]const u8, line: c_int) void {
    std.log.scoped(.lwip).err("assert: {s} in {s}:{}", .{ msg, file, line });
    @panic("lwip assert");
}

/// Wraps after ~49 days, which lwIP expects.
export fn sys_now() u32 {
    return @truncate(hal.time.get_time_since_boot().to_us() / std.time.us_per_ms);
}

export fn sys_init() void {}

export fn sys_mutex_new(ptr: *c.sys_mutex_t) c.err_t {
    const mutex = gpa.create(rtos.Mutex) catch return c.ERR_MEM;
    mutex.* = .{};
    ptr.* = mutex;
    return c.ERR_OK;
}

export fn sys_mutex_free(ptr: *c.sys_mutex_t) void {
    gpa.destroy(cast(rtos.Mutex, ptr.*));
}

export fn sys_mutex_lock(ptr: *c.sys_mutex_t) void {
    cast(rtos.Mutex, ptr.*).lock();
}

export fn sys_mutex_unlock(ptr: *c.sys_mutex_t) void {
    cast(rtos.Mutex, ptr.*).unlock();
}

export fn sys_mbox_new(ptr: *c.sys_mbox_t, size: i32) c.err_t {
    const buffer = gpa.alloc(?*anyopaque, @intCast(size)) catch return c.ERR_MEM;
    const mailbox = gpa.create(Mailbox) catch {
        gpa.free(buffer);
        return c.ERR_MEM;
    };
    mailbox.* = .init(buffer);
    ptr.* = mailbox;
    return c.ERR_OK;
}

export fn sys_mbox_free(ptr: *c.sys_mbox_t) void {
    const mailbox = cast(Mailbox, ptr.*);
    gpa.free(@as([]?*anyopaque, @ptrCast(@alignCast(mailbox.type_erased.buffer))));
    gpa.destroy(mailbox);
    ptr.* = null;
}

export fn sys_mbox_valid(ptr: *c.sys_mbox_t) c_int {
    return @intFromBool(ptr.* != null);
}

export fn sys_mbox_set_invalid(ptr: *c.sys_mbox_t) void {
    ptr.* = null;
}

export fn sys_mbox_post(ptr: *c.sys_mbox_t, element: ?*anyopaque) void {
    cast(Mailbox, ptr.*).put_one(element, .never) catch unreachable;
}

export fn sys_mbox_trypost(ptr: *c.sys_mbox_t, element: ?*anyopaque) c.err_t {
    cast(Mailbox, ptr.*).put_one(element, .non_blocking) catch return c.ERR_MEM;
    return c.ERR_OK;
}

comptime {
    @export(&sys_mbox_trypost, .{ .name = "sys_mbox_trypost_fromisr" });
}

export fn sys_arch_mbox_fetch(ptr: *c.sys_mbox_t, element: *?*anyopaque, ms: u32) u32 {
    const start = hal.time.get_time_since_boot();
    element.* = cast(Mailbox, ptr.*).get_one(timeout(ms)) catch return c.SYS_ARCH_TIMEOUT;
    return msSince(start);
}

export fn sys_arch_mbox_tryfetch(ptr: *c.sys_mbox_t, element: *?*anyopaque) u32 {
    element.* = cast(Mailbox, ptr.*).get_one(.non_blocking) catch return c.SYS_MBOX_EMPTY;
    return 0;
}

export fn sys_sem_new(ptr: *c.sys_sem_t, count: u8) c.err_t {
    const sem = gpa.create(rtos.Semaphore) catch return c.ERR_MEM;
    sem.* = .init(count, 1);
    ptr.* = sem;
    return c.ERR_OK;
}

export fn sys_sem_free(ptr: *c.sys_sem_t) void {
    gpa.destroy(cast(rtos.Semaphore, ptr.*));
}

export fn sys_sem_signal(ptr: *c.sys_sem_t) void {
    cast(rtos.Semaphore, ptr.*).give();
}

export fn sys_arch_sem_wait(ptr: *c.sys_sem_t, ms: u32) u32 {
    const start = hal.time.get_time_since_boot();
    cast(rtos.Semaphore, ptr.*).take_with_timeout(timeout(ms)) catch return c.SYS_ARCH_TIMEOUT;
    return msSince(start);
}

export fn sys_sem_valid(ptr: *c.sys_sem_t) c_int {
    return @intFromBool(ptr.* != null);
}

export fn sys_sem_set_invalid(ptr: *c.sys_sem_t) void {
    ptr.* = null;
}

export fn sys_thread_new(name: [*:0]u8, thread: c.lwip_thread_fn, arg: ?*anyopaque, stacksize: c_int, _: c_int) c.sys_thread_t {
    const run = struct {
        fn run(entry: c.lwip_thread_fn, entry_arg: ?*anyopaque) void {
            entry.?(entry_arg);
        }
    }.run;
    // lwIP's own threads ask for 0.
    return rtos.spawn(gpa, run, .{ thread, arg }, .{
        .name = std.mem.span(name),
        .stack_size = @max(4096, @as(usize, @intCast(stacksize))),
        .priority = @fromBackingInt(2),
    }) catch null;
}
