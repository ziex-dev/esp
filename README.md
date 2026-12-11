# esp

`std.Io` for the ESP32-C3 on [MicroZig](https://github.com/ZigEmbeddedGroup/microzig):
tasks, TCP over lwIP, files on the flash, Wi-Fi and network services. Any `std.Io`
code runs on it unchanged, on a board or in Espressif's QEMU.

## Steps

In an app whose build.zig calls `esp.init(...)` and `fw.install()`:

| Command | |
|---|---|
| `zig build` | build the firmware |
| `zig build esp -- flash` | flash it to the board |
| `zig build esp -- <command>` | run any other esptool command |
| `zig build -Dqemu` | build for QEMU, with a 4 MiB flash image |
| `zig build -Dqemu qemu -- <args>` | boot it with `qemu-system-riscv32` |

`-Dport=<path>` picks the serial port, and `-Ddebug` builds Debug.

Requires Zig 0.17.0.
