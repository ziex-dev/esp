const i2c = @import("i2c.zig");

pub const Reading = @import("sensor/Reading.zig");
pub const ChipTemperature = @import("sensor/ChipTemperature.zig");
pub const sht = @import("sensor/sht.zig");

pub const Sht3x = sht.Sht3x(i2c.Device);
pub const Sht4x = sht.Sht4x(i2c.Device);
