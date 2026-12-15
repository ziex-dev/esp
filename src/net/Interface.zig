/// A network interface bridged to lwIP: frames come in through `input` and go out through `transmit`.
const Interface = @This();

const std = @import("std");
const Io = std.Io;
const c = @import("lwip").c;

netif: c.netif = undefined,
name: *const [2]u8,
/// False when the frame couldn't be sent.
transmit: *const fn (frame: []const u8) bool,
mac: [6]u8 = undefined,
ready: bool = false,

/// Used on lwIP's thread only, so one buffer serves every interface.
var frame: [1600]u8 = undefined;

/// With a static address on a `/24`, or DHCP when `static` is null.
pub fn add(self: *Interface, mac: [6]u8, static: ?[4]u8) !void {
    self.mac = mac;
    var ip: c.ip4_addr_t = .{ .addr = if (static) |a| @bitCast(a) else 0 };
    var mask: c.ip4_addr_t = .{ .addr = if (static != null) @bitCast([4]u8{ 255, 255, 255, 0 }) else 0 };
    if (c.netifapi_netif_add(&self.netif, &ip, &mask, &ip, self, setUp, c.tcpip_input) != c.ERR_OK) return error.Lwip;
    self.ready = true;
}

pub fn input(self: *Interface, data: []const u8) void {
    if (!self.ready) return;
    const p: *c.struct_pbuf = c.pbuf_alloc(c.PBUF_RAW, @intCast(data.len), c.PBUF_POOL) orelse return;
    _ = c.pbuf_take(p, data.ptr, @intCast(data.len));
    if (self.netif.input.?(p, &self.netif) != c.ERR_OK) _ = c.pbuf_free(p);
}

pub fn setLinkUp(self: *Interface) void {
    _ = c.netifapi_netif_common(&self.netif, c.netif_set_link_up, null);
}

pub fn startDhcp(self: *Interface) void {
    _ = c.netifapi_netif_common(&self.netif, null, c.dhcp_start);
}

pub fn stopDhcp(self: *Interface) void {
    _ = c.netifapi_netif_common(&self.netif, c.dhcp_stop, null);
}

/// In network order; 0 until there is one.
pub fn ip4(self: *const Interface) u32 {
    return self.netif.ip_addr.u_addr.ip4.addr;
}

pub const WaitError = Io.Timeout.Error || Io.Cancelable;

pub fn waitForAddress(self: *const Interface, io: Io, timeout: Io.Timeout) WaitError!void {
    const deadline = timeout.toDeadline(io);
    while (self.ip4() == 0) {
        if (expired(io, deadline)) return error.Timeout;
        try io.sleep(.fromMilliseconds(100), .awake);
    }
}

/// Whether a deadline from `Io.Timeout.toDeadline` has passed.
pub fn expired(io: Io, deadline: Io.Timeout) bool {
    const left = deadline.toDurationFromNow(io) orelse return false;
    return left.raw.nanoseconds <= 0;
}

/// Dotted, in a buffer lwIP shares between calls.
pub fn address(self: *const Interface) []const u8 {
    return std.mem.sliceTo(c.ip4addr_ntoa(@ptrCast(&self.netif.ip_addr)), 0);
}

fn of(netif: [*c]c.struct_netif) *Interface {
    return @ptrCast(@alignCast(netif.*.state.?));
}

fn setUp(raw: [*c]c.struct_netif) callconv(.c) c.err_t {
    const self = of(raw);
    const netif: *c.struct_netif = raw;
    netif.name = self.name.*;
    netif.linkoutput = output;
    netif.output = c.etharp_output;
    netif.output_ip6 = c.ethip6_output;
    netif.mtu = 1500;
    netif.flags = c.NETIF_FLAG_BROADCAST | c.NETIF_FLAG_ETHARP | c.NETIF_FLAG_ETHERNET | c.NETIF_FLAG_IGMP | c.NETIF_FLAG_MLD6;
    netif.hwaddr = self.mac;
    netif.hwaddr_len = self.mac.len;
    c.netif_create_ip6_linklocal_address(netif, 1);
    c.netif_set_default(netif);
    c.netif_set_up(netif);
    return c.ERR_OK;
}

fn output(netif: [*c]c.struct_netif, p: [*c]c.struct_pbuf) callconv(.c) c.err_t {
    const len = p.*.tot_len;
    if (c.pbuf_copy_partial(p, &frame, len, 0) != len) return c.ERR_BUF;
    return if (of(netif).transmit(frame[0..len])) c.ERR_OK else c.ERR_IF;
}
