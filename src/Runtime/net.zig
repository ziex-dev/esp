//! TCP sockets over lwIP's netconn API. Handles index `slots`.
const std = @import("std");
const Io = std.Io;
const net = Io.net;
const c = @import("lwip").c;

const Runtime = @import("../Runtime.zig");
const options = @import("../esp.zig").options;

const Slot = struct {
    conn: ?*c.struct_netconn = null,
    rx: ?*c.struct_pbuf = null,
    rx_off: u16 = 0,
};

var slots: [options.max_sockets]Slot = @splat(.{});

/// Whether `operation` would finish without waiting.
pub fn ready(operation: Io.Operation) bool {
    const o = switch (operation) {
        .net_read => |o| o,
        else => return true,
    };
    const s = slot(o.socket_handle) orelse return true;
    if (s.rx != null) return true;
    var p: ?*c.struct_pbuf = null;
    switch (c.netconn_recv_tcp_pbuf_flags(s.conn.?, &p, c.NETCONN_DONTBLOCK)) {
        c.ERR_OK => {
            s.rx = p;
            s.rx_off = 0;
            return true;
        },
        c.ERR_WOULDBLOCK => return false,
        // Closed or failed: the read reports it.
        else => return true,
    }
}

fn slot(handle: net.Socket.Handle) ?*Slot {
    if (handle < 0 or handle >= options.max_sockets) return null;
    const s = &slots[@intCast(handle)];
    return if (s.conn != null) s else null;
}

fn register(conn: *c.struct_netconn) ?net.Socket.Handle {
    for (&slots, 0..) |*s, i| {
        if (@cmpxchgStrong(?*c.struct_netconn, &s.conn, null, conn, .acq_rel, .acquire) == null) {
            s.rx = null;
            s.rx_off = 0;
            return @intCast(i);
        }
    }
    return null;
}

fn release(handle: net.Socket.Handle) void {
    const s = slot(handle) orelse return;
    if (s.rx) |p| _ = c.pbuf_free(p);
    s.rx = null;
    const conn = s.conn.?;
    _ = c.netconn_close(conn);
    _ = c.netconn_delete(conn);
    @atomicStore(?*c.struct_netconn, &s.conn, null, .release);
}

fn toLwip(address: *const net.IpAddress) c.ip_addr_t {
    var out = std.mem.zeroes(c.ip_addr_t);
    switch (address.*) {
        .ip4 => |a| {
            out.u_addr.ip4.addr = @bitCast(a.bytes);
            out.type = c.IPADDR_TYPE_V4;
        },
        .ip6 => |a| {
            out.u_addr.ip6.addr = @bitCast(a.bytes);
            out.type = c.IPADDR_TYPE_V6;
        },
    }
    return out;
}

fn fromLwip(ip: *const c.ip_addr_t, port: u16) net.IpAddress {
    if (ip.type == c.IPADDR_TYPE_V6) return .{ .ip6 = .{ .bytes = @bitCast(ip.u_addr.ip6.addr), .port = port } };
    return .{ .ip4 = .{ .bytes = @bitCast(ip.u_addr.ip4.addr), .port = port } };
}

pub fn listen(
    _: ?*anyopaque,
    address: *const net.IpAddress,
    listen_options: net.IpAddress.ListenOptions,
) net.IpAddress.ListenError!net.Socket {
    if (listen_options.mode != .stream) return error.SocketModeUnsupported;
    var ip = toLwip(address);
    const kind: c.enum_netconn_type = @intCast(switch (address.*) {
        .ip4 => c.NETCONN_TCP,
        .ip6 => c.NETCONN_TCP_IPV6,
    });
    const conn: *c.struct_netconn = c.netconn_new_with_proto_and_callback(kind, 0, null) orelse return error.SystemResources;
    errdefer _ = c.netconn_delete(conn);
    switch (c.netconn_bind(conn, &ip, address.getPort())) {
        c.ERR_OK => {},
        c.ERR_USE => return error.AddressInUse,
        c.ERR_MEM, c.ERR_BUF => return error.SystemResources,
        else => return error.AddressUnavailable,
    }
    const backlog: u8 = @intCast(@min(listen_options.kernel_backlog, options.max_sockets));
    if (c.netconn_listen_with_backlog(conn, backlog) != c.ERR_OK) return error.SystemResources;
    const handle = register(conn) orelse return error.ProcessFdQuotaExceeded;
    return .{ .handle = handle, .address = address.* };
}

pub fn accept(_: ?*anyopaque, server: net.Socket.Handle, _: net.Server.AcceptOptions) net.Server.AcceptError!net.Socket {
    const listener = (slot(server) orelse return error.SocketNotListening).conn.?;
    var conn: ?*c.struct_netconn = null;
    switch (c.netconn_accept(listener, &conn)) {
        c.ERR_OK => {},
        c.ERR_MEM, c.ERR_BUF => return error.SystemResources,
        else => return error.SocketNotListening,
    }
    const accepted = conn.?;
    if (options.read_timeout) |d| accepted.recv_timeout = @intCast(d.toMilliseconds());
    if (options.write_timeout) |d| accepted.send_timeout = @intCast(d.toMilliseconds());
    noDelay(accepted);
    var ip: c.ip_addr_t = std.mem.zeroes(c.ip_addr_t);
    var port: u16 = 0;
    _ = c.netconn_getaddr(accepted, &ip, &port, 0);
    const handle = register(accepted) orelse {
        _ = c.netconn_close(accepted);
        _ = c.netconn_delete(accepted);
        return error.ProcessFdQuotaExceeded;
    };
    return .{ .handle = handle, .address = fromLwip(&ip, port) };
}

/// Sends each write at once. With Nagle's algorithm a response's later writes wait for
/// the ACK of its first, which clients delay by up to ~200 ms.
fn noDelay(conn: *c.struct_netconn) void {
    c.sys_mutex_lock(&c.lock_tcpip_core);
    defer c.sys_mutex_unlock(&c.lock_tcpip_core);
    if (conn.pcb.tcp) |pcb| pcb.*.flags |= c.TF_NODELAY;
}

pub fn close(_: ?*anyopaque, sockets: []const net.Socket) void {
    for (sockets) |s| release(s.handle);
}

pub fn shutdown(_: ?*anyopaque, handle: net.Socket.Handle, how: net.ShutdownHow) net.ShutdownError!void {
    const s = slot(handle) orelse return error.SocketUnconnected;
    const rx: u8 = @intFromBool(how != .send);
    const tx: u8 = @intFromBool(how != .recv);
    if (c.netconn_shutdown(s.conn.?, rx, tx) != c.ERR_OK) return error.SocketUnconnected;
}

pub fn read(o: Io.Operation.NetRead) Io.Operation.NetRead.Result {
    const s = slot(o.socket_handle) orelse return error.SocketUnconnected;
    if (s.rx == null) {
        var p: ?*c.struct_pbuf = null;
        switch (c.netconn_recv_tcp_pbuf(s.conn.?, &p)) {
            c.ERR_OK => {},
            c.ERR_CLSD => return .{ .data_len = 0 },
            c.ERR_RST, c.ERR_ABRT => return error.ConnectionResetByPeer,
            c.ERR_TIMEOUT => return error.ConnectionTimedOut,
            c.ERR_MEM, c.ERR_BUF => return error.SystemResources,
            else => return error.SocketUnconnected,
        }
        s.rx = p;
        s.rx_off = 0;
    }
    const p = s.rx.?;
    var n: usize = 0;
    for (o.data) |buf| {
        const left = p.tot_len - s.rx_off;
        if (left == 0) break;
        const want: u16 = @intCast(@min(buf.len, left));
        const got = c.pbuf_copy_partial(p, buf.ptr, want, s.rx_off);
        s.rx_off += got;
        n += got;
        if (got < buf.len) break;
    }
    if (s.rx_off >= p.tot_len) {
        _ = c.pbuf_free(p);
        s.rx = null;
        s.rx_off = 0;
    }
    return .{ .data_len = n };
}

pub fn write(o: Io.Operation.NetWrite) Io.Operation.NetWrite.Result {
    const s = slot(o.socket_handle) orelse return error.SocketUnconnected;
    return Runtime.writeSplat(Io.Operation.NetWrite.Error, s.conn.?, send, o.header, o.data, o.splat);
}

fn send(conn: *c.struct_netconn, bytes: []const u8) Io.Operation.NetWrite.Error!usize {
    if (bytes.len == 0) return 0;
    var written: usize = 0;
    return switch (c.netconn_write_partly(conn, bytes.ptr, bytes.len, c.NETCONN_COPY, &written)) {
        c.ERR_OK => written,
        c.ERR_RST, c.ERR_ABRT, c.ERR_CLSD => error.ConnectionResetByPeer,
        c.ERR_MEM, c.ERR_BUF => error.SystemResources,
        c.ERR_TIMEOUT, c.ERR_WOULDBLOCK => error.ConnectionTimedOut,
        c.ERR_CONN => error.SocketUnconnected,
        else => error.NetworkDown,
    };
}
