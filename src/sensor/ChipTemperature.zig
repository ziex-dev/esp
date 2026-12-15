/// The chip's own sensor: it reads the die, warmer than the room. QEMU lacks it.
const ChipTemperature = @This();

const std = @import("std");
const Io = std.Io;

const chip = @import("../chip.zig");
const Reading = @import("Reading.zig");

pub const range_celsius = chip.temperature_sensor.range_celsius;

pub fn init(io: Io) Io.Cancelable!ChipTemperature {
    chip.temperature_sensor.enable();
    try io.sleep(.fromMilliseconds(1), .awake);
    return .{};
}

pub fn deinit(_: ChipTemperature) void {
    chip.temperature_sensor.disable();
}

pub fn read(_: ChipTemperature, io: Io) Io.Cancelable!Reading {
    _ = io;
    return .{ .celsius = chip.temperature_sensor.celsius() };
}
