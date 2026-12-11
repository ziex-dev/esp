//! How much of the chip is in use: RAM, flash, the file system and the CPU.
const std = @import("std");
const csr = @import("microzig").cpu.csr;

const esp = @import("esp.zig");
const fs = @import("Runtime/fs.zig");

pub const Usage = struct { used: u32, total: u32, peak: u32 = 0 };

var ram_peak: u32 = 0;

/// SRAM left by the ROM: code and static data, then the heap. `peak` is the most any
/// call has seen.
pub fn ram() Usage {
    const static = addressOf(&microzig_heap_start) - addressOf(&microzig_data_start);
    const heap_size = addressOf(&microzig_heap_end) - addressOf(&microzig_heap_start);
    const used: u32 = @intCast(static + heap_size - esp.heap.free_heap());
    ram_peak = @max(ram_peak, used);
    return .{
        .used = used,
        .total = @intCast(addressOf(&microzig_heap_end) - addressOf(&microzig_data_start)),
        .peak = ram_peak,
    };
}

/// The firmware image.
pub fn flash() Usage {
    const data = addressOf(&microzig_data_end) - addressOf(&microzig_data_start);
    const image = addressOf(&_irom_size) + addressOf(&_drom_size) + data;
    return .{ .used = @intCast(image), .total = fs.flash.size };
}

/// The file system; all zero when it isn't mounted.
pub fn storage() Usage {
    return fs.usage();
}

/// CPU use in percent, since the last call or over half a second at least.
pub fn cpu() u32 {
    return cycles.percent();
}

pub fn init() void {
    cycles.init();
}

/// The core's cycle counter stops while the idle task waits for an interrupt, so the
/// cycles it counts are busy ones.
const cycles = struct {
    const per_us = esp.clock.cpu_clk_freq / std.time.us_per_s;

    var since_us: u64 = 0;
    var busy_at: u32 = 0;
    var last: u32 = 0;

    fn init() void {
        csr.mpcer.write(.{ .cycle = 1 });
        csr.mpcmr.write(.{ .count_en = 1 });
        since_us = esp.micros();
        busy_at = csr.mpccr.read();
    }

    /// The counter wraps after ~26 s, so a longer gap starts over.
    fn percent() u32 {
        const now = esp.micros();
        const elapsed = now - since_us;
        if (elapsed < 500 * std.time.us_per_ms) return last;
        const busy = csr.mpccr.read();
        if (elapsed < 20 * std.time.us_per_s) {
            const total = elapsed * per_us;
            last = @intCast(@min(busy -% busy_at, total) * 100 / total);
        }
        since_us = now;
        busy_at = busy;
        return last;
    }
};

fn addressOf(symbol: *const u8) usize {
    return @intFromPtr(symbol);
}

extern const microzig_data_start: u8;
extern const microzig_data_end: u8;
extern const microzig_heap_start: u8;
extern const microzig_heap_end: u8;
extern const _irom_size: u8;
extern const _drom_size: u8;
