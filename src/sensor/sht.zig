const std = @import("std");
const Io = std.Io;

const Reading = @import("Reading.zig");

/// SHT30/31/35. `Device` needs `Error`, `write(io, bytes)` and `read(io, buffer)`.
pub fn Sht3x(comptime Device: type) type {
    return Sht(Device, .{
        .reset = &.{ 0x30, 0xA2 },
        .reset_time = .fromMilliseconds(2),
        // Single shot, high repeatability, no clock stretching.
        .measure = &.{ 0x24, 0x00 },
        .measure_time = .fromMilliseconds(16),
        .humidity_offset = 0,
        .humidity_span = 100,
    });
}

/// SHT40/41/45. `Device` as for `Sht3x`.
pub fn Sht4x(comptime Device: type) type {
    return Sht(Device, .{
        .reset = &.{0x94},
        .reset_time = .fromMilliseconds(1),
        // High precision.
        .measure = &.{0xFD},
        .measure_time = .fromMilliseconds(9),
        .humidity_offset = -6,
        .humidity_span = 125,
    });
}

const Model = struct {
    reset: []const u8,
    reset_time: Io.Duration,
    measure: []const u8,
    /// The datasheet's longest conversion, rounded up.
    measure_time: Io.Duration,
    humidity_offset: f32,
    humidity_span: f32,
};

fn Sht(comptime Device: type, comptime model: Model) type {
    return struct {
        const Self = @This();

        device: Device,
        mutex: Io.Mutex = .init,

        /// 0x45 for an SHT3x with ADDR high.
        pub const default_address: u7 = 0x44;

        pub const Error = Device.Error || Io.Cancelable || error{BadChecksum};

        pub fn init(io: Io, device: Device) Error!Self {
            try device.write(io, model.reset);
            try io.sleep(model.reset_time, .awake);
            return .{ .device = device };
        }

        pub fn read(self: *Self, io: Io) Error!Reading {
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);
            try self.device.write(io, model.measure);
            try io.sleep(model.measure_time, .awake);
            var data: [6]u8 = undefined;
            try self.device.read(io, &data);
            const temperature = try word(data[0..3]);
            const humidity = try word(data[3..6]);
            return .{
                .celsius = -45 + 175 * fraction(temperature),
                .humidity = std.math.clamp(model.humidity_offset + model.humidity_span * fraction(humidity), 0, 100),
            };
        }
    };
}

/// Big-endian, then CRC-8 (polynomial 0x31, initial 0xFF).
fn word(bytes: *const [3]u8) error{BadChecksum}!u16 {
    if (std.hash.crc.@"CRC-8/NRSC-5".hash(bytes[0..2]) != bytes[2]) return error.BadChecksum;
    return std.mem.readInt(u16, bytes[0..2], .big);
}

fn fraction(raw: u16) f32 {
    return @as(f32, @floatFromInt(raw)) / std.math.maxInt(u16);
}

const FakeDevice = struct {
    log: *std.ArrayList(u8),
    response: [6]u8,

    pub const Error = error{NoAcknowledge};

    pub fn write(dev: FakeDevice, _: Io, bytes: []const u8) Error!void {
        dev.log.appendSlice(std.testing.allocator, bytes) catch return error.NoAcknowledge;
    }

    pub fn read(dev: FakeDevice, _: Io, buffer: []u8) Error!void {
        @memcpy(buffer, &dev.response);
    }
};

test word {
    // The datasheet's example.
    try std.testing.expectEqual(0xBEEF, try word(&.{ 0xBE, 0xEF, 0x92 }));
    try std.testing.expectError(error.BadChecksum, word(&.{ 0xBE, 0xEF, 0x00 }));
}

test Sht4x {
    const io = std.testing.io;
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(std.testing.allocator);
    // 40% of full scale: 25 °C, 44% RH.
    const raw = [2]u8{ 0x66, 0x66 };
    const crc = std.hash.crc.@"CRC-8/NRSC-5".hash(&raw);
    const device: FakeDevice = .{ .log = &log, .response = raw ++ .{crc} ++ raw ++ .{crc} };

    var sensor: Sht4x(FakeDevice) = try .init(io, device);
    const reading = try sensor.read(io);
    try std.testing.expectEqualSlices(u8, &.{ 0x94, 0xFD }, log.items);
    try std.testing.expectApproxEqAbs(25, reading.celsius, 0.01);
    try std.testing.expectApproxEqAbs(44, reading.humidity.?, 0.01);
}

test Sht3x {
    const io = std.testing.io;
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(std.testing.allocator);
    const device: FakeDevice = .{ .log = &log, .response = .{ 0x66, 0x66, 0x00, 0x66, 0x66, 0x00 } };

    var sensor: Sht3x(FakeDevice) = try .init(io, device);
    try std.testing.expectError(error.BadChecksum, sensor.read(io));
    try std.testing.expectEqualSlices(u8, &.{ 0x30, 0xA2, 0x24, 0x00 }, log.items);
}
