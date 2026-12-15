const std = @import("std");
const c = @import("lwip").c;

const esp = @import("esp.zig");

pub const Interface = @import("net/Interface.zig");
pub const ethernet = @import("net/ethernet.zig");
pub const wifi = @import("net/wifi.zig");

/// Starts lwIP and the machine's interface.
pub fn init(gpa: std.mem.Allocator, io: std.Io) !void {
    c.tcpip_init(null, null);
    if (esp.qemu) try ethernet.init(gpa, io) else try wifi.init(gpa, io);
}

/// A DHCP server for an interface with a static `/24` address, such as Wi-Fi's access
/// point. It leases `.10` up, names itself as router and DNS server, and can point
/// clients at a captive portal (RFC 8910).
pub const dhcp = struct {
    pub const Options = struct {
        /// The portal's URL, such as "http://192.168.4.1/".
        captive_portal: ?[]const u8 = null,
        lease: std.Io.Duration = .fromSeconds(3600),
    };

    const first_lease = 10;
    const magic = [4]u8{ 99, 130, 83, 99 };

    const message_type = struct {
        const discover = 1;
        const offer = 2;
        const request = 3;
        const ack = 5;
    };

    const option = struct {
        const pad = 0;
        const subnet_mask = 1;
        const router = 3;
        const dns = 6;
        const lease_time = 51;
        const message_type = 53;
        const server = 54;
        const captive_portal = 114;
        const end = 255;
    };

    var options: Options = .{};
    /// The MAC each address is leased to: index `i` has `first_lease + i`.
    var leases: [8]?[6]u8 = @splat(null);

    pub fn serve(interface: *Interface, server_options: Options) !void {
        options = server_options;
        try udp.serve(interface, 67, receive);
    }

    fn receive(packet: udp.Packet) void {
        const msg = packet.data;
        const boot_request = 1;
        if (msg.len < 240 or msg[0] != boot_request or !std.mem.eql(u8, msg[236..240], &magic)) return;
        const kind = find(msg[240..], option.message_type) orelse return;
        if (kind.len != 1) return;
        const reply_kind: u8 = switch (kind[0]) {
            message_type.discover => message_type.offer,
            message_type.request => message_type.ack,
            else => return,
        };
        const server: [4]u8 = @bitCast(packet.interface.ip4());
        const ip = lease(server, msg[28..34].*);

        var buf: [400]u8 = @splat(0);
        buf[0] = 2; // boot reply
        buf[1] = 1; // Ethernet
        buf[2] = 6; // MAC length
        @memcpy(buf[4..8], msg[4..8]); // transaction ID
        @memcpy(buf[10..12], msg[10..12]); // flags
        @memcpy(buf[16..20], &ip);
        @memcpy(buf[20..24], &server);
        @memcpy(buf[28..44], msg[28..44]); // client hardware address
        @memcpy(buf[236..240], &magic);
        var w: std.Io.Writer = .fixed(buf[240..]);
        writeOptions(&w, server, reply_kind) catch return;
        packet.broadcast(buf[0 .. 240 + w.end], 68);
    }

    fn writeOptions(w: *std.Io.Writer, server: [4]u8, reply_kind: u8) std.Io.Writer.Error!void {
        try w.writeAll(&.{ option.message_type, 1, reply_kind });
        try w.writeAll(&.{ option.server, 4 });
        try w.writeAll(&server);
        try w.writeAll(&.{ option.lease_time, 4 });
        try w.writeInt(u32, @intCast(options.lease.toSeconds()), .big);
        try w.writeAll(&.{ option.subnet_mask, 4, 255, 255, 255, 0 });
        try w.writeAll(&.{ option.router, 4 });
        try w.writeAll(&server);
        try w.writeAll(&.{ option.dns, 4 });
        try w.writeAll(&server);
        if (options.captive_portal) |url| {
            try w.writeAll(&.{ option.captive_portal, @intCast(url.len) });
            try w.writeAll(url);
        }
        try w.writeByte(option.end);
    }

    fn lease(server: [4]u8, mac: [6]u8) [4]u8 {
        const index = for (leases, 0..) |leased, i| {
            if (leased) |m| if (std.mem.eql(u8, &m, &mac)) break i;
        } else for (leases, 0..) |leased, i| {
            if (leased == null) break i;
        } else blk: {
            // Full: the oldest client has likely left.
            leases = @splat(null);
            break :blk 0;
        };
        leases[index] = mac;
        return .{ server[0], server[1], server[2], @intCast(first_lease + index) };
    }

    fn find(options_field: []const u8, code: u8) ?[]const u8 {
        var i: usize = 0;
        while (i + 1 < options_field.len) {
            const kind = options_field[i];
            if (kind == option.end) return null;
            if (kind == option.pad) {
                i += 1;
                continue;
            }
            const len = options_field[i + 1];
            if (i + 2 + len > options_field.len) return null;
            if (kind == code) return options_field[i + 2 ..][0..len];
            i += 2 + len;
        }
        return null;
    }
};

/// A DNS server that answers every A query with the interface's own address, as a
/// captive portal's does. Other queries get no answers.
pub const dns = struct {
    pub fn serve(interface: *Interface) !void {
        try udp.serve(interface, 53, receive);
    }

    fn receive(packet: udp.Packet) void {
        const msg = packet.data;
        if (msg.len < 17 or msg[2] & 0x80 != 0 or std.mem.readInt(u16, msg[4..6], .big) != 1) return;
        var end: usize = 12;
        while (end < msg.len and msg[end] != 0) end += 1 + msg[end];
        end += 5;
        if (end > msg.len) return;
        const is_a = std.mem.readInt(u16, msg[end - 4 ..][0..2], .big) == 1;

        var buf: [300]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        w.writeAll(msg[0..2]) catch return;
        w.writeAll(&.{ 0x81, 0x80, 0, 1, 0, @intFromBool(is_a), 0, 0, 0, 0 }) catch return;
        w.writeAll(msg[12..end]) catch return;
        if (is_a) {
            const address: [4]u8 = @bitCast(packet.interface.ip4());
            w.writeAll(&.{ 0xC0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4 }) catch return;
            w.writeAll(&address) catch return;
        }
        packet.reply(w.buffered());
    }
};

/// Answers mDNS queries for `<hostname>.local` with the interface's IPv4 address.
/// lwIP's responder takes a single label; this one takes any name, such as `my.board`.
pub const mdns = struct {
    const port = 5353;
    const ttl_s = 120;

    var pcb: ?*c.struct_udp_pcb = null;
    var interface: *Interface = undefined;
    /// `hostname.local` as DNS labels, such as "\x02my\x05board\x05local\x00".
    var name_buf: [128]u8 = undefined;
    var name: []const u8 = "";

    pub fn start(netif: *Interface, hostname: []const u8) !void {
        interface = netif;
        name = try encode(&name_buf, hostname);
        if (c.tcpip_callback(open, null) != c.ERR_OK) return error.Lwip;
    }

    fn open(_: ?*anyopaque) callconv(.c) void {
        const p = c.udp_new_ip_type(c.IPADDR_TYPE_V4) orelse return;
        _ = c.igmp_joingroup_netif(&interface.netif, &group().u_addr.ip4);
        if (c.udp_bind(p, @ptrCast(c.IP4_ADDR_ANY), port) != c.ERR_OK) return c.udp_remove(p);
        c.udp_recv(p, receive, null);
        pcb = p;
        announce(0, null, &.{});
    }

    fn receive(_: ?*anyopaque, _: ?*c.struct_udp_pcb, p: ?*c.struct_pbuf, from: [*c]const c.ip_addr_t, from_port: u16) callconv(.c) void {
        defer _ = c.pbuf_free(p);
        var buf: [512]u8 = undefined;
        const query = buf[0..c.pbuf_copy_partial(p, &buf, buf.len, 0)];
        if (query.len < 12 or query[2] & 0x80 != 0) return; // too short, or a response
        const id = std.mem.readInt(u16, query[0..2], .big);
        var questions = std.mem.readInt(u16, query[4..6], .big);

        var at: usize = 12;
        while (questions > 0) : (questions -= 1) {
            const q_start = at;
            const matches = nameEquals(query, &at) orelse return;
            if (at + 4 > query.len) return;
            const q_type = std.mem.readInt(u16, query[at..][0..2], .big);
            at += 4;
            // A, AAAA or any. AAAA gets an answer saying there is only an A record: one
            // that never came would hold up the lookup for seconds.
            if (!matches or (q_type != 1 and q_type != 28 and q_type != 255)) continue;
            // From a port other than 5353 it's plain DNS ("legacy unicast"), which
            // wants the reply sent back with its ID and question.
            if (from_port != port) return announce(id, .{ from, from_port }, query[q_start..at]);
            return announce(0, null, &.{});
        }
    }

    fn announce(id: u16, to: ?struct { [*c]const c.ip_addr_t, u16 }, question: []const u8) void {
        const p = pcb orelse return;
        const ip = interface.ip4();
        if (ip == 0) return;

        var buf: [300]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        const unicast = to != null;
        w.writeInt(u16, id, .big) catch return;
        w.writeInt(u16, 0x8400, .big) catch return; // response, authoritative
        w.writeInt(u16, @intFromBool(unicast), .big) catch return;
        w.writeInt(u16, 2, .big) catch return; // answers: A and NSEC
        w.writeInt(u32, 0, .big) catch return;
        if (unicast) w.writeAll(question) catch return;
        // IN, plus "cache flush" for multicast: these answers replace any cached ones.
        const class: u16 = if (unicast) 1 else 0x8001;
        const ttl: u32 = if (unicast) 10 else ttl_s;
        w.writeAll(name) catch return;
        w.writeAll(&.{ 0, 1 }) catch return; // A
        w.writeInt(u16, class, .big) catch return;
        w.writeInt(u32, ttl, .big) catch return;
        w.writeInt(u16, 4, .big) catch return;
        w.writeAll(std.mem.asBytes(&ip)) catch return;
        // NSEC: the name has an A record and nothing else (RFC 6762 §6.1).
        w.writeAll(name) catch return;
        w.writeAll(&.{ 0, 47 }) catch return;
        w.writeInt(u16, class, .big) catch return;
        w.writeInt(u32, ttl, .big) catch return;
        w.writeInt(u16, @intCast(name.len + 3), .big) catch return;
        w.writeAll(name) catch return;
        w.writeAll(&.{ 0, 1, 0x40 }) catch return; // window 0, one byte: type 1 (A)

        const out = c.pbuf_alloc(c.PBUF_TRANSPORT, @intCast(w.end), c.PBUF_RAM) orelse return;
        defer _ = c.pbuf_free(out);
        _ = c.pbuf_take(out, &buf, @intCast(w.end));
        if (to) |dest| {
            _ = c.udp_sendto(p, out, dest[0], dest[1]);
        } else {
            var group_addr = group();
            _ = c.udp_sendto(p, out, &group_addr, port);
        }
    }

    /// 224.0.0.251
    fn group() c.ip_addr_t {
        var addr: c.ip_addr_t = std.mem.zeroes(c.ip_addr_t);
        addr.type = c.IPADDR_TYPE_V4;
        addr.u_addr.ip4.addr = std.mem.nativeToBig(u32, 0xE00000FB);
        return addr;
    }

    /// Compares the name at `at.*`, which may use compression pointers, with `name`,
    /// and moves `at` past it. Null if the message is malformed.
    fn nameEquals(msg: []const u8, at: *usize) ?bool {
        var pos = at.*;
        var jumped = false;
        var ours: usize = 0;
        var equal = true;
        for (0..32) |_| {
            if (pos >= msg.len) return null;
            const len = msg[pos];
            if (len & 0xC0 == 0xC0) {
                if (pos + 1 >= msg.len) return null;
                if (!jumped) at.* = pos + 2;
                jumped = true;
                pos = (@as(usize, len & 0x3F) << 8) | msg[pos + 1];
                continue;
            }
            if (pos + 1 + len > msg.len) return null;
            const label = msg[pos .. pos + 1 + len];
            if (equal) {
                equal = ours + label.len <= name.len and name[ours] == len and
                    std.ascii.eqlIgnoreCase(label[1..], name[ours + 1 .. ours + 1 + len]);
                ours += label.len;
            }
            pos += label.len;
            if (len == 0) {
                if (!jumped) at.* = pos;
                return equal and ours == name.len;
            }
        }
        return null;
    }

    fn encode(buf: []u8, hostname: []const u8) ![]const u8 {
        var w: std.Io.Writer = .fixed(buf);
        var labels = std.mem.splitScalar(u8, hostname, '.');
        while (labels.next()) |label| {
            if (label.len == 0 or label.len > 63) return error.InvalidHostname;
            try w.writeByte(@intCast(label.len));
            try w.writeAll(label);
        }
        try w.writeAll("\x05local\x00");
        return w.buffered();
    }
};

/// UDP services on lwIP's raw API, each bound to one interface and port.
const udp = struct {
    const Packet = struct {
        data: []const u8,
        pcb: *c.struct_udp_pcb,
        interface: *Interface,
        from: [*c]const c.ip_addr_t,
        from_port: u16,

        fn reply(packet: Packet, data: []const u8) void {
            send(packet, data, packet.from, packet.from_port);
        }

        fn broadcast(packet: Packet, data: []const u8, port: u16) void {
            var to: c.ip_addr_t = std.mem.zeroes(c.ip_addr_t);
            to.type = c.IPADDR_TYPE_V4;
            to.u_addr.ip4.addr = 0xFFFFFFFF;
            send(packet, data, &to, port);
        }

        fn send(packet: Packet, data: []const u8, to: [*c]const c.ip_addr_t, port: u16) void {
            const p = c.pbuf_alloc(c.PBUF_TRANSPORT, @intCast(data.len), c.PBUF_RAM) orelse return;
            defer _ = c.pbuf_free(p);
            _ = c.pbuf_take(p, data.ptr, @intCast(data.len));
            _ = c.udp_sendto_if(packet.pcb, p, to, port, &packet.interface.netif);
        }
    };

    /// Calls `handler` with each datagram to `port` on `interface`, on lwIP's thread.
    fn serve(interface: *Interface, port: u16, comptime handler: fn (Packet) void) !void {
        const Service = struct {
            var bound: *Interface = undefined;
            var bound_port: u16 = 0;

            fn open(_: ?*anyopaque) callconv(.c) void {
                const pcb = c.udp_new_ip_type(c.IPADDR_TYPE_V4) orelse return;
                if (c.udp_bind(pcb, @ptrCast(c.IP4_ADDR_ANY), bound_port) != c.ERR_OK) return c.udp_remove(pcb);
                c.udp_bind_netif(pcb, &bound.netif);
                c.udp_recv(pcb, receive, null);
            }

            fn receive(_: ?*anyopaque, pcb: ?*c.struct_udp_pcb, p: ?*c.struct_pbuf, from: [*c]const c.ip_addr_t, from_port: u16) callconv(.c) void {
                defer _ = c.pbuf_free(p);
                var buf: [576]u8 = undefined;
                const len = c.pbuf_copy_partial(p, &buf, buf.len, 0);
                handler(.{ .data = buf[0..len], .pcb = pcb.?, .interface = bound, .from = from, .from_port = from_port });
            }
        };
        Service.bound = interface;
        Service.bound_port = port;
        if (c.tcpip_callback(Service.open, null) != c.ERR_OK) return error.Lwip;
    }
};
