const std = @import("std");
const Io = std.Io;

const Interface = @import("microzig").drivers.base.I2C_Device;

pub const Address = Interface.Address;

/// Shares a MicroZig `I2C_Device` between tasks, holding the bus for each transfer.
pub const Bus = struct {
    inner: Interface,
    mutex: Io.Mutex = .init,
    /// For `interface`, whose calls take no `Io`.
    io: Io = undefined,

    pub fn init(inner: Interface) Bus {
        return .{ .inner = inner };
    }

    pub fn device(bus: *Bus, address: u7) Device {
        return .{ .bus = bus, .address = @fromBackingInt(address) };
    }

    /// The bus as a MicroZig `I2C_Device`, for MicroZig's drivers. Not cancelable.
    pub fn interface(bus: *Bus, io: Io) Interface {
        bus.io = io;
        return .{ .ptr = bus, .vtable = &vtable };
    }

    /// Addresses that acknowledge an empty write.
    pub fn scan(bus: *Bus, io: Io) Io.Cancelable!std.StaticBitSet(128) {
        try bus.mutex.lock(io);
        defer bus.mutex.unlock(io);
        var found: std.StaticBitSet(128) = .empty;
        // 0x00–0x07 and 0x78–0x7F are reserved.
        for (0x08..0x78) |a| {
            bus.inner.write(@fromBackingInt(@as(u7, @intCast(a))), &.{}) catch continue;
            found.set(a);
        }
        return found;
    }

    const vtable: Interface.VTable = .{
        .writev_fn = writev,
        .readv_fn = readv,
        .writev_then_readv_fn = writevThenReadv,
    };

    fn writev(ctx: *anyopaque, address: Address, chunks: []const []const u8) Interface.InterfaceError!void {
        const bus: *Bus = @ptrCast(@alignCast(ctx));
        bus.mutex.lockUncancelable(bus.io);
        defer bus.mutex.unlock(bus.io);
        return bus.inner.writev(address, chunks);
    }

    fn readv(ctx: *anyopaque, address: Address, chunks: []const []u8) Interface.InterfaceError!usize {
        const bus: *Bus = @ptrCast(@alignCast(ctx));
        bus.mutex.lockUncancelable(bus.io);
        defer bus.mutex.unlock(bus.io);
        return bus.inner.readv(address, chunks);
    }

    fn writevThenReadv(ctx: *anyopaque, address: Address, write_chunks: []const []const u8, read_chunks: []const []u8) Interface.InterfaceError!void {
        const bus: *Bus = @ptrCast(@alignCast(ctx));
        bus.mutex.lockUncancelable(bus.io);
        defer bus.mutex.unlock(bus.io);
        return bus.inner.writev_then_readv(address, write_chunks, read_chunks);
    }
};

/// Drivers like `sensor.Sht4x` accept any type with this `Error`, `write` and `read`.
pub const Device = struct {
    bus: *Bus,
    address: Address,

    pub const Error = Interface.InterfaceError || Io.Cancelable;

    pub fn write(dev: Device, io: Io, bytes: []const u8) Error!void {
        try dev.bus.mutex.lock(io);
        defer dev.bus.mutex.unlock(io);
        try dev.bus.inner.write(dev.address, bytes);
    }

    pub fn read(dev: Device, io: Io, buffer: []u8) Error!void {
        try dev.bus.mutex.lock(io);
        defer dev.bus.mutex.unlock(io);
        if (try dev.bus.inner.read(dev.address, buffer) != buffer.len) return error.NoData;
    }

    /// Holds the bus across both transfers.
    pub fn writeRead(dev: Device, io: Io, bytes: []const u8, buffer: []u8) Error!void {
        try dev.bus.mutex.lock(io);
        defer dev.bus.mutex.unlock(io);
        try dev.bus.inner.write_then_read(dev.address, bytes, buffer);
    }
};
