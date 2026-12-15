const std = @import("std");
const Io = std.Io;
const ledc = @import("microzig").hal.ledc;

pub const fade_step: Io.Duration = .fromMilliseconds(10);

/// Fades a MicroZig PWM channel through `std.Io`; MicroZig's own fade spins the CPU.
pub fn fade(channel: ledc.Channel, io: Io, from: u15, to: u15, duration: Io.Duration) Io.Cancelable!void {
    const total_us = duration.toMicroseconds();
    const start: Io.Timestamp = .now(io, .awake);
    while (true) {
        const elapsed_us = start.untilNow(io, .awake).toMicroseconds();
        if (elapsed_us >= total_us) break;
        const duty = @as(i64, from) + @divTrunc((@as(i64, to) - from) * elapsed_us, total_us);
        channel.set_duty(@intCast(duty));
        try io.sleep(fade_step, .awake);
    }
    channel.set_duty(to);
}
