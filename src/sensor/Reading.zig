const Reading = @This();

const std = @import("std");

celsius: f32,
/// Relative, in percent.
humidity: ?f32 = null,

pub fn fahrenheit(reading: Reading) f32 {
    return reading.celsius * 9 / 5 + 32;
}

pub fn format(reading: Reading, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{d:.1} °C", .{reading.celsius});
    if (reading.humidity) |h| try w.print(", {d:.0}% RH", .{h});
}
