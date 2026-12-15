const Info = @This();

const std = @import("std");
const microzig = @import("microzig");

const chip = @import("chip.zig");
const esp = @import("esp.zig");

model: chip.Model,
/// From the eFuses.
mac: [6]u8,
cpu_hz: u32,
flash_size: u32,
reset_reason: ResetReason,

pub fn read() Info {
    return .{
        .model = chip.model,
        .mac = microzig.hal.efuse.read_mac(),
        .cpu_hz = esp.clock.cpu_clk_freq,
        .flash_size = chip.flash_size,
        .reset_reason = chip.resetReason(),
    };
}

/// A panic restarts, so it reads as `.software`.
pub const ResetReason = chip.ResetReason;

pub fn format(info: Info, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{s}, {d} MHz, {d} MiB flash, MAC ", .{
        chip.name,
        info.cpu_hz / 1_000_000,
        info.flash_size / (1024 * 1024),
    });
    for (info.mac, 0..) |byte, i| try w.print("{s}{x:0>2}", .{ if (i == 0) "" else ":", byte });
    try w.writeAll(", reset: ");
    if (std.enums.tagName(ResetReason, info.reset_reason)) |name|
        try w.writeAll(name)
    else
        try w.print("0x{x:0>2}", .{@backingInt(info.reset_reason)});
}
