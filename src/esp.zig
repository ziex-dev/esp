const std = @import("std");
const microzig = @import("microzig");
const fs = @import("Runtime/fs.zig");

pub const ClockDevice = @import("ClockDevice.zig");
pub const Heap = @import("Heap.zig");
pub const Info = @import("Info.zig");
pub const Runtime = @import("Runtime.zig");
pub const chip = @import("chip.zig");
pub const gpio = @import("gpio.zig");
pub const i2c = @import("i2c.zig");
pub const net = @import("net.zig");
pub const pwm = @import("pwm.zig");
pub const sensor = @import("sensor.zig");
pub const usage = @import("usage.zig");

pub const hal = microzig.hal;
pub const drivers = microzig.drivers;
pub const qemu = @import("config").qemu;

const rtos = microzig.hal.rtos;

/// Set with `pub const esp_options: esp.Options` in the app's root file.
pub const Options = struct {
    /// 80 or 160 MHz.
    cpu_freq: u32 = 160_000_000,
    max_sockets: u16 = 12,
    /// The stack of each `std.Io` task, such as a server's workers.
    task_stack_size: u32 = 32 * 1024,
    /// The stack of the boot task, which runs `main`.
    main_stack_size: u32 = 16 * 1024,
    /// The file system's flash region, after the firmware. A size of 0 means none.
    fs_offset: u32 = 0x200000,
    fs_size: u32 = 0x200000,
    max_files: u8 = 4,
    max_dirs: u8 = 4,
    /// How long a peer may stall halfway through a request or message.
    read_timeout: ?std.Io.Duration = .fromSeconds(2),
    write_timeout: ?std.Io.Duration = .fromSeconds(5),
};

pub const options: Options = if (@hasDecl(@import("root"), "esp_options")) @import("root").esp_options else .{};

pub const clock: microzig.hal.clocks.Config = .init_comptime(options.cpu_freq);

pub var heap: Heap = undefined;
pub const allocator: std.mem.Allocator = heap.allocator();
pub const io: std.Io = runtime.io();

var runtime: Runtime = undefined;

pub fn boot() !void {
    heap = try .init(options.main_stack_size);
    runtime = .init(allocator);
    try net.init(allocator, io);
    if (options.fs_size == 0) return;
    if (usage.flash().used > options.fs_offset) {
        std.log.err("fs: not mounted, the firmware reaches its region at 0x{x}", .{options.fs_offset});
    } else fs.mount() catch |err| std.log.err("fs: {t}", .{err});
}

/// The chip's MAC address, clock, flash size and why it last reset.
pub fn info() Info {
    return .read();
}

pub fn restart() noreturn {
    microzig.chip.peripherals.RTC_CNTL.OPTIONS0.modify(.{ .SW_SYS_RST = 1 });
    while (true) {}
}

/// An RTOS task, spawned like a `std.Thread`. Prefer `std.Io`'s `concurrent`; spawn
/// a thread for a task that needs its own stack size.
pub const Thread = struct {
    task: *rtos.Task,

    pub const SpawnConfig = struct {
        stack_size: usize = 4096,
    };

    pub fn spawn(config: SpawnConfig, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) !Thread {
        return .{ .task = try rtos.spawn(allocator, function, args, .{ .stack_size = config.stack_size }) };
    }
};

pub const std_options: std.Options = .{
    .log_level = .info,
    .log_scope_levels = &.{
        .{ .scope = .esp_radio, .level = .err },
        .{ .scope = .esp_radio_timer, .level = .err },
        .{ .scope = .esp_radio_wifi, .level = .err },
        .{ .scope = .esp_radio_osi, .level = .err },
    },
    .logFn = Runtime.log,
    // `std.Io.failing`, which `Runtime` builds on, needs a page size.
    .page_size_min = 4096,
    .page_size_max = 4096,
};

pub const microzig_options: microzig.Options = .{
    .interrupts = .{
        .interrupt30 = microzig.hal.radio.interrupt_handler,
        .interrupt31 = rtos.interrupt_handler,
    },
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = 8192 } },
    .hal = .{
        .rtos = .{ .enable = true },
        .radio = .{ .wifi = net.wifi.options },
    },
};

/// Restarts rather than halts, so the app comes back by itself.
pub fn panic(message: []const u8, _: ?usize) noreturn {
    std.log.err("panic: {s}, restarting", .{message});
    restart();
}

comptime {
    _ = @import("lwip/sys_arch.zig");
}
