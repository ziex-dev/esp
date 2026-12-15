const std = @import("std");
const Io = std.Io;

const chip = @import("chip.zig");
const esp = @import("esp.zig");
const fs = @import("Runtime/fs.zig");

pub const Usage = struct {
    used: u32,
    total: u32,
};

pub const Ram = struct {
    used: u32,
    total: u32,
    /// Since boot.
    peak: u32,
    /// The largest allocation that would succeed now.
    largest_free: u32,
};

pub fn ram() Ram {
    const static = symbol(&microzig_heap_start) - symbol(&microzig_data_start);
    const heap_size = symbol(&microzig_heap_end) - symbol(&microzig_heap_start);
    const heap_used = heap_size - esp.heap.freeBytes();
    // The heap's own count omits chunk headers; this exact reading tops it up.
    const heap_peak = @max(heap_used, esp.heap.peak.fetchMax(heap_used, .monotonic));
    return .{
        .used = @intCast(static + heap_used),
        .total = @intCast(static + heap_size),
        .peak = @intCast(static + heap_peak),
        .largest_free = @intCast(esp.heap.largestFree()),
    };
}

pub fn flash() Usage {
    const data = symbol(&microzig_data_end) - symbol(&microzig_data_start);
    const image = symbol(&_irom_size) + symbol(&_drom_size) + data;
    return .{ .used = @intCast(image), .total = chip.flash_size };
}

/// All zero when the file system isn't mounted.
pub fn storage() Usage {
    return fs.usage();
}

/// CPU load. Each caller keeps its own, so callers don't reset each other's window.
pub const Cpu = struct {
    start: Io.Timestamp,
    busy_cycles: u32,

    const cycles_per_us = esp.clock.cpu_clk_freq / std.time.us_per_s;
    const max_window_us = std.math.maxInt(u32) / cycles_per_us;

    pub fn init(io: Io) Cpu {
        chip.busy_cycles.enable();
        return .{ .start = .now(io, .awake), .busy_cycles = chip.busy_cycles.read() };
    }

    /// Percent busy since `init` or the last call. Null past the counter's span (~26 s).
    pub fn percent(cpu: *Cpu, io: Io) ?u8 {
        const now: Io.Timestamp = .now(io, .awake);
        const busy_cycles = chip.busy_cycles.read();
        const elapsed_us = cpu.start.durationTo(now).toMicroseconds();
        const busy = busy_cycles -% cpu.busy_cycles;
        cpu.* = .{ .start = now, .busy_cycles = busy_cycles };
        if (elapsed_us <= 0 or elapsed_us > max_window_us) return null;
        const total: u64 = @as(u64, @intCast(elapsed_us)) * cycles_per_us;
        return @intCast(@min(busy, total) * 100 / total);
    }
};

fn symbol(s: *const u8) usize {
    return @intFromPtr(s);
}

extern const microzig_data_start: u8;
extern const microzig_data_end: u8;
extern const microzig_heap_start: u8;
extern const microzig_heap_end: u8;
extern const _irom_size: u8;
extern const _drom_size: u8;
