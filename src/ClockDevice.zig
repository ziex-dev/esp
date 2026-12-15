/// A MicroZig `ClockDevice` that sleeps through `std.Io`; the port's own spins.
const ClockDevice = @This();

const std = @import("std");
const Io = std.Io;
const microzig = @import("microzig");
const hal = microzig.hal;
const Interface = microzig.drivers.base.ClockDevice;

io: Io,

pub fn interface(clock: *ClockDevice) Interface {
    return .{ .ptr = clock, .vtable = &vtable };
}

const vtable: Interface.VTable = .{
    .get_time_since_boot = timeSinceBoot,
    .sleep = sleep,
};

fn timeSinceBoot(_: *anyopaque) microzig.drivers.time.Absolute {
    return hal.time.get_time_since_boot();
}

fn sleep(ctx: *anyopaque, us: u64) void {
    const clock: *ClockDevice = @ptrCast(@alignCast(ctx));
    // A task can't sleep under a tick, so short delays (1-Wire timing) spin.
    if (us < hal.rtos.Duration.us_per_tick) return hal.time.sleep_us(us);
    clock.io.sleep(.fromMicroseconds(@intCast(us)), .awake) catch {};
}
