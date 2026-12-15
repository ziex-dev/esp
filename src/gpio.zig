const std = @import("std");
const Io = std.Io;
const microzig = @import("microzig");
const GPIO = microzig.chip.peripherals.GPIO;

const chip = @import("chip.zig");

/// MicroZig's pin. Its `toggle` reads the input, so enable input on pins you toggle.
pub const Pin = microzig.hal.gpio.Pin;

/// Pin `n`, refused at compile time if reserved (`chip.reservedPin`).
pub const pin = chip.pin;

pub const Edge = enum(u3) {
    rising = 1,
    falling = 2,
    any = 3,
};

/// Edges are latched in hardware, so shorter pulses aren't missed.
pub const poll_interval: Io.Duration = .fromMilliseconds(1);

pub const WaitError = Io.Timeout.Error || Io.Cancelable;

/// Waits for the next `edge` on an input pin.
pub fn wait(input: Pin, io: Io, edge: Edge, timeout: Io.Timeout) WaitError!void {
    const n = @backingInt(input);
    const mask = @as(u26, 1) << n;
    // Latched in STATUS; PIN_INT_ENA stays off, so no CPU interrupt.
    GPIO.PIN[n].modify(.{ .PIN_INT_TYPE = @backingInt(edge) });
    defer GPIO.PIN[n].modify(.{ .PIN_INT_TYPE = 0 });
    GPIO.STATUS_W1TC.write(.{ .STATUS_W1TC = mask });
    defer GPIO.STATUS_W1TC.write(.{ .STATUS_W1TC = mask });

    const deadline = timeout.toTimestamp(io);
    while (GPIO.STATUS.read().INTERRUPT & mask == 0) {
        try io.checkCancel();
        if (deadline) |d| if (d.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
        try io.sleep(poll_interval, .awake);
    }
}
