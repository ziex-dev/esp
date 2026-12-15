//! Host tools for build.zig:
//!
//!     tools esptool <esptool> <chip> <firmware.bin> [esptool args]
//!     tools flash-image <flash size> <firmware.bin> <flash.bin>
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 5) return error.Usage;
    const Command = enum { esptool, @"flash-image" };
    switch (std.meta.stringToEnum(Command, args[1]) orelse return error.Usage) {
        .esptool => try esptool(init.io, arena, args[2], args[3], args[4], args[5..]),
        .@"flash-image" => try flashImage(init.io, arena, try std.fmt.parseInt(usize, args[2], 10), args[3], args[4]),
    }
}

/// Runs esptool for `chip`, with `flash` standing for writing the firmware.
fn esptool(io: std.Io, arena: std.mem.Allocator, exe: []const u8, chip: []const u8, firmware: []const u8, args: []const [:0]const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ exe, "--chip", chip });
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "flash")) {
            try argv.appendSlice(arena, &.{ "--baud", "460800", "--after", "hard-reset", "write-flash", "0x0", firmware });
        } else try argv.append(arena, arg);
    }
    var child = try std.process.spawn(io, .{ .argv = argv.items });
    std.process.exit(switch (try child.wait(io)) {
        .exited => |code| code,
        else => 1,
    });
}

/// Lays the firmware over erased flash, for QEMU.
fn flashImage(io: std.Io, arena: std.mem.Allocator, flash_size: usize, firmware_path: []const u8, flash_path: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const firmware = try cwd.readFileAlloc(io, firmware_path, arena, .limited(flash_size + 1));
    if (firmware.len > flash_size) return error.FirmwareTooLarge;
    const flash = try arena.alloc(u8, flash_size);
    @memset(flash, 0xFF);
    @memcpy(flash[0..firmware.len], firmware);
    try cwd.writeFile(io, .{ .sub_path = flash_path, .data = flash });
}
