/// MicroZig's heap, counting live bytes for `usage.ram`'s peak.
const Heap = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const microzig = @import("microzig");

child: microzig.Allocator,
/// Excludes chunk headers.
in_use: std.atomic.Value(usize) = .init(0),
/// Also raised by `usage.ram`'s exact readings.
peak: std.atomic.Value(usize) = .init(0),

/// `reserve` bytes stay free for the boot task's stack.
pub fn init(reserve: usize) microzig.Allocator.Error!Heap {
    return .{ .child = try .init_with_heap(reserve) };
}

pub fn allocator(heap: *Heap) Allocator {
    return .{ .ptr = heap, .vtable = &vtable };
}

pub fn freeBytes(heap: *Heap) usize {
    return heap.child.free_heap();
}

pub fn largestFree(heap: *Heap) usize {
    return heap.child.max_alloc_size();
}

const vtable: Allocator.VTable = .{
    .alloc = alloc,
    .resize = resize,
    .remap = remap,
    .free = free,
};

fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
    const heap: *Heap = @ptrCast(@alignCast(ctx));
    const ptr = heap.child.allocator().rawAlloc(len, alignment, ret_addr) orelse return null;
    heap.grow(len);
    return ptr;
}

fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
    const heap: *Heap = @ptrCast(@alignCast(ctx));
    if (!heap.child.allocator().rawResize(memory, alignment, new_len, ret_addr)) return false;
    heap.adjust(memory.len, new_len);
    return true;
}

fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    const heap: *Heap = @ptrCast(@alignCast(ctx));
    const ptr = heap.child.allocator().rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
    heap.adjust(memory.len, new_len);
    return ptr;
}

fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
    const heap: *Heap = @ptrCast(@alignCast(ctx));
    heap.child.allocator().rawFree(memory, alignment, ret_addr);
    _ = heap.in_use.fetchSub(memory.len, .monotonic);
}

fn adjust(heap: *Heap, old_len: usize, new_len: usize) void {
    if (new_len > old_len) heap.grow(new_len - old_len) else _ = heap.in_use.fetchSub(old_len - new_len, .monotonic);
}

fn grow(heap: *Heap, len: usize) void {
    const in_use = heap.in_use.fetchAdd(len, .monotonic) + len;
    _ = heap.peak.fetchMax(in_use, .monotonic);
}
