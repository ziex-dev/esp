//! Wi-Fi on MicroZig's radio driver, bridged to lwIP: a station that joins a network,
//! and an open access point beside it.
const std = @import("std");
const Io = std.Io;
const hal = @import("microzig").hal;
const rtos = hal.rtos;
const radio = hal.radio;

const esp = @import("../esp.zig");
const Interface = @import("Interface.zig");

const log = std.log.scoped(.wifi);

pub const max_ssid_len = 32;
pub const max_password_len = 64;

pub const options: radio.wifi.Options = .{ .on_packet_received = onPacket, .on_event = onEvent };

/// Devices on the access point.
pub var clients: std.atomic.Value(u32) = .init(0);
/// From the scan at boot, strongest first.
pub var networks: []const Network = &.{};

pub const Network = struct {
    ssid_buf: [max_ssid_len]u8,
    ssid_len: u8,
    rssi: i8,
    channel: u8,
    auth: radio.wifi.AuthMethod,

    pub fn ssid(network: *const Network) []const u8 {
        return network.ssid_buf[0..network.ssid_len];
    }
};

pub const ConnectError = error{ NotFound, WrongPassword, Timeout } || radio.wifi.ConfigError || Io.Cancelable;

var networks_buf: [12]Network = undefined;
var joined_buf: [max_ssid_len]u8 = undefined;
var joined_len: u8 = 0;
var sta: Interface = .{ .name = "w0", .transmit = transmit(.sta) };
var ap: Interface = .{ .name = "a0", .transmit = transmit(.ap) };
var access_point_config: ?radio.wifi.Config.AccessPoint = null;
/// Why the station last lost or failed to get a connection.
var last_reason: std.atomic.Value(u16) = .init(0);

pub fn init(gpa: std.mem.Allocator, io: Io) !void {
    // Frame buffers are ~1.6 KiB each: the driver's defaults would take the app's RAM.
    try radio.wifi.init(gpa, .{
        .static_rx_buf_num = 5,
        .dynamic_rx_buf_num = 6,
        .dynamic_tx_buf_num = 6,
        .rx_ba_win = 5,
    });
    try sta.add(radio.read_mac(.sta), null);
    sta.startDhcp();
    try radio.wifi.apply(.{ .sta = .{ .ssid = "" } });
    try radio.wifi.start();
    while (!radio.wifi.get_sta_state().is_started()) try io.sleep(.fromMilliseconds(100), .awake);
    try scan();
}

/// Joins `network` and waits for an address from DHCP. With the access point up, it
/// moves to the network's channel, and its devices may drop off for a moment.
pub fn connect(io: Io, network: []const u8, password: []const u8, timeout: Io.Timeout) ConnectError!void {
    var auth: radio.wifi.AuthMethod = if (password.len == 0) .none else .wpa2_personal;
    for (networks) |*n| {
        if (std.mem.eql(u8, n.ssid(), network)) auth = n.auth;
    }
    try configure(.{ .ssid = network, .password = password, .auth_method = auth });
    sta.startDhcp();
    last_reason.store(0, .monotonic);
    errdefer radio.wifi.disconnect() catch {};

    const deadline = timeout.toDeadline(io);
    while (radio.wifi.get_sta_state() != .connected) {
        if (Interface.expired(io, deadline)) return failure();
        try radio.wifi.connect();
        for (0..50) |_| {
            if (radio.wifi.get_sta_state() == .connected) break;
            try io.sleep(.fromMilliseconds(100), .awake);
        }
        if (failure() == error.WrongPassword) return error.WrongPassword;
    }
    sta.setLinkUp();
    try sta.waitForAddress(io, deadline);
    joined_len = @intCast(@min(network.len, max_ssid_len));
    @memcpy(joined_buf[0..joined_len], network[0..joined_len]);
}

/// Rejoins after losing the network, such as when the router restarts.
pub fn stayConnected(io: Io) void {
    while (true) {
        io.sleep(.fromSeconds(5), .awake) catch return;
        if (radio.wifi.get_sta_state() == .connected) continue;
        log.info("reconnecting to `{s}`", .{joined()});
        radio.wifi.connect() catch {};
    }
}

/// Starts an open network at `ip`, `/24`, beside the station.
pub fn startAccessPoint(name: []const u8, ip: [4]u8) !*Interface {
    sta.stopDhcp();
    access_point_config = .{ .ssid = name, .channel = 6, .max_connections = 4 };
    try radio.wifi.stop();
    try configure(.{ .ssid = "" });
    try radio.wifi.start();
    try ap.add(radio.read_mac(.ap), ip);
    ap.setLinkUp();
    return &ap;
}

/// The network `connect` last joined.
pub fn joined() []const u8 {
    return joined_buf[0..joined_len];
}

pub fn station() *Interface {
    return &sta;
}

/// In dBm; 0 when not connected.
pub fn rssi() i8 {
    if (esp.qemu) return 0;
    // `wifi_ap_record_t` has bitfields, so it's opaque to Zig: `rssi` is at offset 44.
    var record: [128]u8 align(4) = undefined;
    if (radio.wifi.c.esp_wifi_sta_get_ap_info(@ptrCast(&record)) != 0) return 0;
    return @bitCast(record[44]);
}

/// Only at boot: scanning later has hung the driver once connected, and would move the
/// access point's channel.
fn scan() !void {
    var results = try radio.wifi.scan(.{});
    defer results.deinit();
    var len: usize = 0;
    next: while (try results.next()) |result| {
        if (result.ssid.len == 0 or result.ssid.len > max_ssid_len) continue;
        for (networks_buf[0..len]) |*n| if (std.mem.eql(u8, n.ssid(), result.ssid)) {
            n.rssi = @max(n.rssi, result.rssi);
            continue :next;
        };
        if (len == networks_buf.len) continue;
        const n = &networks_buf[len];
        n.* = .{
            .ssid_buf = undefined,
            .ssid_len = @intCast(result.ssid.len),
            .rssi = result.rssi,
            .channel = result.primary_channel,
            .auth = result.auth_mode orelse .none,
        };
        @memcpy(n.ssid_buf[0..result.ssid.len], result.ssid);
        len += 1;
    }
    // `std.mem.sort` would keep a 20 KiB buffer on the stack.
    std.sort.insertion(Network, networks_buf[0..len], {}, stronger);
    networks = networks_buf[0..len];
}

fn stronger(_: void, a: Network, b: Network) bool {
    return a.rssi > b.rssi;
}

fn failure() ConnectError {
    const wc = radio.wifi.c;
    return switch (@as(c_int, last_reason.load(.monotonic))) {
        wc.WIFI_REASON_NO_AP_FOUND,
        wc.WIFI_REASON_NO_AP_FOUND_W_COMPATIBLE_SECURITY,
        wc.WIFI_REASON_NO_AP_FOUND_IN_AUTHMODE_THRESHOLD,
        wc.WIFI_REASON_NO_AP_FOUND_IN_RSSI_THRESHOLD,
        => error.NotFound,
        wc.WIFI_REASON_AUTH_EXPIRE,
        wc.WIFI_REASON_4WAY_HANDSHAKE_TIMEOUT,
        wc.WIFI_REASON_AUTH_FAIL,
        wc.WIFI_REASON_HANDSHAKE_TIMEOUT,
        => error.WrongPassword,
        else => error.Timeout,
    };
}

fn configure(station_config: radio.wifi.Config.Station) radio.wifi.ConfigError!void {
    if (access_point_config) |ap_config| {
        try radio.wifi.apply(.{ .ap_sta = .{ .ap = ap_config, .sta = station_config } });
    } else {
        try radio.wifi.apply(.{ .sta = station_config });
    }
}

fn onEvent(event: radio.wifi.Event) void {
    switch (event) {
        .StaDisconnected => |d| {
            last_reason.store(@intCast(d.reason), .monotonic);
            log.warn("disconnected, reason {}", .{d.reason});
        },
        .ApStaconnected => _ = clients.fetchAdd(1, .monotonic),
        .ApStadisconnected => _ = clients.fetchSub(1, .monotonic),
        else => {},
    }
}

fn onPacket(comptime interface: radio.wifi.Interface, data: []const u8) void {
    (if (interface == .sta) &sta else &ap).input(data);
}

/// A dropped frame stalls TCP until a retransmit, seconds later: this waits out a
/// full queue instead.
fn transmit(comptime interface: radio.wifi.Interface) *const fn ([]const u8) bool {
    return struct {
        fn send(frame: []const u8) bool {
            for (0..100) |_| {
                radio.wifi.send_packet(interface, frame) catch |err| switch (err) {
                    error.OutOfMemory, error.TooManyPacketsInFlight => {
                        rtos.sleep(.from_ms(1));
                        continue;
                    },
                    else => return false,
                };
                return true;
            }
            return false;
        }
    }.send;
}
