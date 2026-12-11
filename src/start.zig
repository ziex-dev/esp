const std = @import("std");
const microzig = @import("microzig");

const esp = @import("esp");
const app = @import("main");

pub fn main() callconv(.c) void {
    esp.boot() catch |err| @panic(@errorName(err));
    const result = if (@typeInfo(@TypeOf(app.main)).@"fn".param_types.len == 0)
        app.main()
    else
        app.main(.{ .args = .{ .vector = {} }, .environ = .empty });
    result catch |err| @panic(@errorName(err));
}

pub fn init() void {
    microzig.hal.init_sequence(esp.clock);
}

pub const esp_options: esp.Options = if (@hasDecl(app, "esp_options")) app.esp_options else .{};
pub const std_options = esp.std_options;
pub const microzig_options = esp.microzig_options;
pub const std_options_debug_io = esp.io;
pub const std_options_cwd = esp.Runtime.cwd;
pub const panic = std.debug.FullPanic(esp.panic);

comptime {
    _ = microzig.export_startup();
}
