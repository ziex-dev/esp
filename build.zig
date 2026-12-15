const std = @import("std");
const microzig = @import("microzig");

const MicroBuild = microzig.MicroBuild(.{ .esp = true });

/// Chips MicroZig supports. src/chip.zig follows the target chosen here.
pub const Chip = enum {
    esp32_c3,

    fn target(chip: Chip, mb: *MicroBuild) *const microzig.Target {
        return switch (chip) {
            .esp32_c3 => mb.ports.esp.chips.esp32_c3_direct_boot,
        };
    }

    fn ldDir(chip: Chip) []const u8 {
        return @tagName(chip);
    }

    /// esptool's and QEMU's name for it.
    fn espName(chip: Chip) []const u8 {
        return switch (chip) {
            .esp32_c3 => "esp32c3",
        };
    }

    fn flashSize(chip: Chip) u32 {
        return switch (chip) {
            .esp32_c3 => 4 * 1024 * 1024,
        };
    }
};

pub const Options = struct {
    root_source_file: std.Build.LazyPath,
    chip: Chip = .esp32_c3,
    name: []const u8 = "firmware",
    /// Defaults to `.small`, or `.debug` with `-Ddebug`, which doesn't fit a 4 MiB flash.
    optimize: ?std.lang.Optimize = null,
    /// Build for Espressif's QEMU rather than a board. Defaults to `-Dqemu`.
    qemu: ?bool = null,
};

pub const Firmware = struct {
    b: *std.Build,
    dep: *std.Build.Dependency,
    mb: *MicroBuild,
    firmware: *MicroBuild.Firmware,
    exe: *std.Build.Step.Compile,
    /// The `esp` module, for other modules that import it.
    module: *std.Build.Module,
    chip: Chip,
    qemu: bool,

    /// Wraps the app's root in src/start.zig and adds the install, `esp` and `qemu`
    /// steps. Call it last: `main` gets the imports its module has by then.
    pub fn install(fw: Firmware) void {
        const b = fw.b;
        const root = fw.exe.root_module;
        root.addImport("esp", fw.module);
        const main = b.createModule(.{ .root_source_file = root.root_source_file });
        var it = root.import_table.iterator();
        while (it.next()) |entry| main.addImport(entry.key_ptr.*, entry.value_ptr.*);
        root.root_source_file = fw.dep.path("src/start.zig");
        root.addImport("main", main);

        fw.mb.install_firmware(fw.firmware, .{});
        fw.mb.install_firmware(fw.firmware, .{ .format = .elf });
        if (fw.qemu) fw.addQemuStep() else fw.addEsptoolStep();
    }

    fn addQemuStep(fw: Firmware) void {
        const b = fw.b;
        const image = b.addRunArtifact(tools(b, fw.dep.path("build/tools.zig")));
        image.addArg("flash-image");
        image.addArg(b.fmt("{d}", .{fw.chip.flashSize()}));
        image.addFileArg(fw.firmware.get_emitted_bin(null));
        const flash = image.addOutputFileArg2("flash.bin", .{});
        const install_flash = b.addInstallFile(flash, b.fmt("firmware/{s}-flash.bin", .{fw.exe.name}));
        b.getInstallStep().dependOn(&install_flash.step);

        const run = b.addSystemCommand(&.{ "qemu-system-riscv32", "-nographic", "-icount", "3", "-machine", fw.chip.espName(), "-drive" });
        run.addPrefixedFileArg("if=mtd,format=raw,file=", flash);
        run.addPassthruArgs();
        run.stdio = .inherit;
        b.step("qemu", "Boot the firmware in QEMU; arguments go to qemu-system-riscv32").dependOn(&run.step);
    }

    /// Runs this package's own `esptool` step, so esptool is fetched only when used.
    fn addEsptoolStep(fw: Firmware) void {
        const b = fw.b;
        const port = b.option([]const u8, "port", "Serial port (default: esptool picks)");
        const run = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "esptool", "--build-file" });
        run.addFileArg(fw.dep.path("build.zig"));
        run.addArgs(&.{ "--", fw.chip.espName() });
        run.addFileArg(fw.firmware.get_emitted_bin(null));
        if (port) |p| run.addArgs(&.{ "--port", p });
        run.addPassthruArgs();
        run.step.dependOn(b.getInstallStep());
        b.step("esp", "esptool: -- flash, or its own arguments").dependOn(&run.step);
    }
};

/// Null until the build runner has fetched MicroZig's lazy dependencies.
pub fn init(b: *std.Build, options: Options) ?Firmware {
    const dep = b.dependencyFromBuildZig(@This(), .{});
    const debug = b.option(bool, "debug", "Debug build (larger than a 4 MiB flash)") orelse false;
    const optimize = options.optimize orelse if (debug) std.lang.Optimize.debug else .small;
    const qemu = options.qemu orelse b.option(bool, "qemu", "Build for Espressif's QEMU rather than a board") orelse false;

    const mz_dep = dep.builder.dependency("microzig", .{});
    const mb = MicroBuild.init(b, mz_dep) orelse return null;
    const port = mz_dep.builder.dependency("port/espressif/esp", .{});
    const firmware = mb.add_firmware(.{
        .name = options.name,
        .target = options.chip.target(mb),
        .optimize = optimize,
        .root_source_file = options.root_source_file,
        .linker_script = .{ .generate = .memory_regions, .file = directBootScript(b, dep, port, options.chip) },
    });

    const target = b.resolveTargetQuery(firmware.target.zig_target);
    const libc = dep.builder.dependency("foundation_libc", .{
        .target = target,
        .optimize = optimize,
        .single_threaded = true,
    }).artifact("foundation");
    const lwip = dep.builder.dependency("lwip", .{
        .target = target,
        .optimize = optimize,
        .include_dir = dep.path("src/lwip/include"),
    }).module("lwip");
    lwip.linkLibrary(libc);

    // std's socket handles are `void` without libc, but foundation libc has none of
    // the headers std would look for.
    firmware.exe.root_module.link_libc = true;
    firmware.exe.setLibCFile(b.addWriteFiles().add("libc.txt",
        \\include_dir=/no-libc
        \\sys_include_dir=/no-libc
        \\crt_dir=/no-libc
        \\msvc_lib_dir=
        \\kernel32_lib_dir=
        \\gcc_dir=
        \\darwin_sdk_dir=
        \\haiku_dir=
        \\
    ));

    const module = b.createModule(.{ .root_source_file = dep.path("src/esp.zig") });
    module.addImport("microzig", firmware.exe.root_module.import_table.get("microzig").?);
    module.addImport("lwip", lwip);
    module.addImport("lfs", littlefs(b, dep, module, target, optimize, libc));
    const config = b.addOptions();
    config.addOption(bool, "qemu", qemu);
    module.addOptions("config", config);

    return .{
        .b = b,
        .dep = dep,
        .mb = mb,
        .firmware = firmware,
        .exe = firmware.exe,
        .module = module,
        .chip = options.chip,
        .qemu = qemu,
    };
}

/// The `esptool` step, run on its own by `Firmware`'s `esp` step.
pub fn build(b: *std.Build) void {
    if (b.pkg_hash.len != 0) return;
    const host = b.graph.host.result;
    const name: []const u8 = switch (host.os.tag) {
        .macos => if (host.cpu.arch == .aarch64) "macos-arm64" else "macos-amd64",
        .windows => "windows-amd64",
        else => switch (host.cpu.arch) {
            .aarch64 => "linux-aarch64",
            .arm => "linux-armv7",
            else => "linux-amd64",
        },
    };
    const step = b.step("esptool", "Run esptool");
    const dep = b.dependencyLazy(name, .{}) catch return;
    const exe_name = if (host.os.tag == .windows) "esptool.exe" else "esptool";
    const run = b.addRunArtifact(tools(b, b.path("build/tools.zig")));
    run.addArg("esptool");
    run.addFileArg(dep.path(b.fmt("esptool-{s}/{s}", .{ name, exe_name })));
    run.addPassthruArgs();
    run.stdio = .inherit;
    step.dependOn(&run.step);
}

fn tools(b: *std.Build, source: std.Build.LazyPath) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = "tools",
        .root_module = b.createModule(.{ .root_source_file = source, .target = b.graph.host }),
    });
}

/// LittleFS without malloc (Runtime/fs.zig gives it buffers), asserts or logging.
fn littlefs(
    b: *std.Build,
    dep: *std.Build.Dependency,
    module: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    libc: *std.Build.Step.Compile,
) *std.Build.Module {
    const lfs = dep.builder.dependency("littlefs", .{});
    const flags: []const []const u8 = &.{ "-DLFS_NO_MALLOC", "-DLFS_NO_ASSERT", "-DLFS_NO_DEBUG", "-DLFS_NO_WARN", "-DLFS_NO_ERROR" };
    const translate = b.addTranslateC(.{
        .root_source_file = lfs.path("lfs.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    translate.addIncludePath(libc.getEmittedIncludeTree());
    for (flags) |flag| translate.defineCMacro(flag["-D".len..], null);
    module.addCSourceFiles(.{ .root = lfs.path(""), .files = &.{ "lfs.c", "lfs_util.c" }, .flags = flags });
    module.linkLibrary(libc);
    return translate.createModule();
}

/// The port's direct-boot script, with ld/direct_boot.ld's sections in place of its
/// own: they align `.rodata` to 64 bytes rather than 8.
fn directBootScript(b: *std.Build, dep: *std.Build.Dependency, port: *std.Build.Dependency, chip: Chip) std.Build.LazyPath {
    const cat = b.addRunArtifact(port.artifact("cat"));
    cat.addFileArg(dep.path("ld/direct_boot.ld"));
    cat.addFileArg(port.path(b.fmt("ld/{s}/common_sections.ld", .{chip.ldDir()})));
    cat.addFileArg(port.path(b.fmt("ld/{s}/rom_functions.ld", .{chip.ldDir()})));
    return cat.addOutputFileArg2("direct_boot.ld", .{});
}
