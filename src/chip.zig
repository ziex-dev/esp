//! What differs between ESP32 chips. Each `switch (model)` fails to compile for a chip
//! MicroZig adds, marking what to port.
const std = @import("std");
const microzig = @import("microzig");
const csr = microzig.cpu.csr;

pub const Model = microzig.hal.compatibility.Chip;
pub const model: Model = microzig.hal.compatibility.chip;

pub const name: []const u8 = switch (model) {
    .esp32_c3 => "ESP32-C3",
};

pub const flash_size: u32 = switch (model) {
    .esp32_c3 => 4 * 1024 * 1024,
};

pub const gpio_count: u8 = switch (model) {
    .esp32_c3 => 22,
};

/// Why pin `n` is reserved, if it is.
pub fn reservedPin(comptime n: u8) ?[]const u8 {
    if (n >= gpio_count) return std.fmt.comptimePrint("the {s} has GPIO0–{d}", .{ name, gpio_count - 1 });
    return switch (model) {
        .esp32_c3 => switch (n) {
            12...17 => "it runs the SPI flash",
            18, 19 => "it runs the USB serial port, where logs go",
            20, 21 => if (@import("config").qemu) "it runs UART0, where QEMU's logs go" else null,
            else => null,
        },
    };
}

/// MicroZig's pin `n`, refused at compile time if reserved.
pub fn pin(comptime n: u8) microzig.hal.gpio.Pin {
    if (comptime reservedPin(n)) |why| @compileError(std.fmt.comptimePrint("GPIO{d}: {s}", .{ n, why }));
    return microzig.hal.gpio.num(n);
}

pub const ResetReason = switch (model) {
    .esp32_c3 => enum(u6) {
        power_on = 0x01,
        software = 0x03,
        deep_sleep = 0x05,
        group0_watchdog = 0x07,
        group1_watchdog = 0x08,
        rtc_watchdog = 0x09,
        cpu_group0_watchdog = 0x0b,
        cpu_software = 0x0c,
        cpu_rtc_watchdog = 0x0d,
        brownout = 0x0f,
        system_rtc_watchdog = 0x10,
        cpu_group1_watchdog = 0x11,
        super_watchdog = 0x12,
        clock_glitch = 0x13,
        efuse_crc = 0x14,
        usb_uart = 0x15,
        usb_jtag = 0x16,
        power_glitch = 0x17,
        _,

        pub fn isWatchdog(reason: @This()) bool {
            return switch (reason) {
                .group0_watchdog,
                .group1_watchdog,
                .rtc_watchdog,
                .cpu_group0_watchdog,
                .cpu_rtc_watchdog,
                .system_rtc_watchdog,
                .cpu_group1_watchdog,
                .super_watchdog,
                => true,
                else => false,
            };
        }
    },
};

pub fn resetReason() ResetReason {
    return switch (model) {
        .esp32_c3 => @fromBackingInt(@intCast(microzig.chip.peripherals.RTC_CNTL.RESET_STATE.read().RESET_CAUSE_PROCPU)),
    };
}

/// Stops while the CPU idles, so it counts busy cycles. Wraps at 2^32.
pub const busy_cycles = struct {
    pub fn enable() void {
        switch (model) {
            .esp32_c3 => {
                csr.mpcer.write(.{ .cycle = 1 });
                csr.mpcmr.write(.{ .count_en = 1 });
            },
        }
    }

    pub fn read() u32 {
        return switch (model) {
            .esp32_c3 => csr.mpccr.read(),
        };
    }
};

pub const temperature_sensor = switch (model) {
    .esp32_c3 => struct {
        const peripherals = microzig.chip.peripherals;

        /// Within 1 °C. DAC setting and formula from ESP-IDF's `temperature_sensor_ll.h`.
        pub const range_celsius: [2]f32 = .{ -10, 80 };
        const dac = 15;

        pub fn enable() void {
            microzig.hal.system.enable_clocks_and_release_reset(.{ .apb_saradc = true, .tsens = true });
            // Power up the analog domain holding the sensor's DAC.
            const ana_config: *volatile u32 = @ptrFromInt(0x6000E044);
            const ana_config2: *volatile u32 = @ptrFromInt(0x6000E048);
            ana_config.* &= ~@as(u32, 1 << 18); // I2C_SAR_FORCE_PD
            ana_config2.* |= 1 << 16; // I2C_SAR_FORCE_PU
            microzig.hal.rom.functions.esp_rom_regi2c_write_mask(0x69, 0, 0x6, 3, 0, dac); // I2C_SARADC_TSENS_DAC
            peripherals.APB_SARADC.TSENS_CTRL2.modify(.{ .TSENS_CLK_SEL = 1 }); // the crystal
            peripherals.APB_SARADC.APB_TSENS_CTRL.modify(.{ .TSENS_PU = 1 });
        }

        pub fn disable() void {
            peripherals.APB_SARADC.APB_TSENS_CTRL.modify(.{ .TSENS_PU = 0 });
        }

        pub fn celsius() f32 {
            const raw: f32 = @floatFromInt(peripherals.APB_SARADC.APB_TSENS_CTRL.read().TSENS_OUT);
            return 0.4386 * raw - 20.52;
        }
    },
};

/// The Ethernet MAC Espressif's QEMU emulates.
pub const qemu_ethernet_base: usize = switch (model) {
    .esp32_c3 => 0x600CD000,
};
