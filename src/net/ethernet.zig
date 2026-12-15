//! The OpenCores Ethernet MAC that Espressif's QEMU emulates in place of Wi-Fi, on its
//! user-mode network: behind NAT, with DHCP. Received frames are polled.
const std = @import("std");
const Io = std.Io;
const rtos = @import("microzig").hal.rtos;

const Interface = @import("Interface.zig");
const chip = @import("../chip.zig");

const registers: *volatile [21]u32 = @ptrFromInt(chip.qemu_ethernet_base);
const descriptors: *volatile [128]Descriptor = @ptrFromInt(chip.qemu_ethernet_base + 0x400);

const Descriptor = extern struct { flags: u32, buffer: u32 };

const reg = struct {
    const moder = 0;
    const packetlen = 6;
    const tx_bd_num = 8;
    const mac_addr0 = 16;
    const mac_addr1 = 17;
};

const moder = struct {
    const rx_enable = 0x1;
    const tx_enable = 0x2;
    const broadcast = 0x8;
    const promiscuous = 0x20;
    const reset = 0x800;
};

const flag = struct {
    const ready = 0x8000;
    const empty = 0x8000;
    const wrap = 0x2000;
    const pad = 0x1000;
    const crc = 0x800;
};

const max_frame = 1536;
const rx_count = 8;
/// Descriptor 0 transmits; the rest receive.
const rx_first = 1;

var rx_buffers: [rx_count][max_frame]u8 align(4) = undefined;
var eth: Interface = .{ .name = "e0", .transmit = transmit };

pub fn init(gpa: std.mem.Allocator, io: Io) !void {
    registers[reg.moder] = moder.reset;
    registers[reg.moder] = 0;
    registers[reg.tx_bd_num] = rx_first;
    registers[reg.packetlen] = 64 << 16 | max_frame;
    for (0..rx_count) |i| {
        descriptors[rx_first + i].buffer = @intFromPtr(&rx_buffers[i]);
        descriptors[rx_first + i].flags = rxFlags(i);
    }
    registers[reg.moder] = moder.rx_enable | moder.tx_enable | moder.broadcast | moder.promiscuous;

    const low = registers[reg.mac_addr0];
    const high = registers[reg.mac_addr1];
    const mac: [6]u8 = .{ @truncate(high >> 8), @truncate(high), @truncate(low >> 24), @truncate(low >> 16), @truncate(low >> 8), @truncate(low) };
    try eth.add(mac, null);
    eth.setLinkUp();
    eth.startDhcp();
    // Not `io.concurrent`, which would give it a full `task_stack_size`.
    _ = try rtos.spawn(gpa, receive, .{io}, .{ .stack_size = 4096 });
}

pub fn interface() *Interface {
    return &eth;
}

fn rxFlags(i: usize) u32 {
    return @as(u32, flag.empty) | @as(u32, if (i == rx_count - 1) flag.wrap else 0);
}

fn receive(io: Io) void {
    var i: usize = 0;
    while (true) {
        const descriptor = &descriptors[rx_first + i];
        const flags = descriptor.flags;
        if (flags & flag.empty != 0) {
            io.sleep(.fromMilliseconds(1), .awake) catch return;
            continue;
        }
        // QEMU appends a zeroed frame check sequence.
        const len = (flags >> 16) -| 4;
        eth.input(rx_buffers[i][0..len]);
        descriptor.flags = rxFlags(i);
        i = (i + 1) % rx_count;
    }
}

/// QEMU sends the frame as the descriptor is written, so `frame` may be reused at once.
fn transmit(frame: []const u8) bool {
    const descriptor = &descriptors[0];
    if (descriptor.flags & flag.ready != 0) return false;
    descriptor.buffer = @intFromPtr(frame.ptr);
    descriptor.flags = @as(u32, @intCast(frame.len)) << 16 | flag.ready | flag.wrap | flag.pad | flag.crc;
    return true;
}
