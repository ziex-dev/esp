const std = @import("std");
const Io = std.Io;
const microzig = @import("microzig");
const hal = microzig.hal;
const rtos = hal.rtos;
const c = @import("lfs");

const writeSplat = @import("../Runtime.zig").writeSplat;
const Usage = @import("../usage.zig").Usage;
const options = @import("../esp.zig").options;

const cache_size = 256;
const path_max = 256;

var lfs: c.lfs_t = undefined;
var config: c.struct_lfs_config = undefined;
var mounted = false;
/// From the last `lfs_fs_size`, which reads every metadata block; null once a write
/// may have changed it.
var used_blocks: ?u32 = null;
var mutex: rtos.Mutex = .{};

var read_buf: [cache_size]u8 align(4) = undefined;
var prog_buf: [cache_size]u8 align(4) = undefined;
var lookahead_buf: [16]u8 align(4) = undefined;
/// For reads and writes LittleFS makes straight from an unaligned caller's buffer.
var bounce: [cache_size]u8 align(4) = undefined;

const File = struct {
    open: bool = false,
    file: c.lfs_file_t = undefined,
    cfg: c.struct_lfs_file_config = undefined,
    buf: [cache_size]u8 align(4) = undefined,
};

const Dir = struct {
    open: bool = false,
    path_buf: [path_max]u8 = undefined,
    path_len: usize = 0,
    /// Open while a `Dir.Reader` reads it.
    iter: ?c.lfs_dir_t = null,
    /// Read, but not yet returned: it didn't fit the reader's buffer.
    pending: ?c.struct_lfs_info = null,

    fn path(dir: *const Dir) []const u8 {
        return dir.path_buf[0..dir.path_len];
    }
};

var files: [options.max_files]File = @splat(.{});
var dirs: [options.max_dirs]Dir = @splat(.{});
var root_dir: Dir = .{ .open = true };

// Past the sockets' and stdio's handles.
const file_base: Io.File.Handle = 64;
const dir_base: Io.Dir.Handle = 128;
pub const root: Io.Dir = .{ .handle = -1 };

pub fn mount() !void {
    config = std.mem.zeroes(c.struct_lfs_config);
    config.read = &bdRead;
    config.prog = &bdProg;
    config.erase = &bdErase;
    config.sync = &bdSync;
    config.read_size = 16;
    config.prog_size = 16;
    config.block_size = flash.sector_size;
    config.block_count = options.fs_size / flash.sector_size;
    config.block_cycles = 500;
    config.cache_size = cache_size;
    config.lookahead_size = lookahead_buf.len;
    config.read_buffer = &read_buf;
    config.prog_buffer = &prog_buf;
    config.lookahead_buffer = &lookahead_buf;
    if (c.lfs_mount(&lfs, &config) != 0) {
        std.log.info("fs: formatting {d} KiB at 0x{x}", .{ options.fs_size / 1024, options.fs_offset });
        if (c.lfs_format(&lfs, &config) != 0 or c.lfs_mount(&lfs, &config) != 0) return error.Mount;
    }
    mounted = true;
}

pub fn usage() Usage {
    if (!mounted) return .{ .used = 0, .total = 0 };
    mutex.lock();
    defer mutex.unlock();
    const blocks = used_blocks orelse blk: {
        const n: u32 = @intCast(@max(0, c.lfs_fs_size(&lfs)));
        used_blocks = n;
        break :blk n;
    };
    return .{ .used = blocks * flash.sector_size, .total = options.fs_size };
}

fn address(block: c.lfs_block_t, off: c.lfs_off_t) u32 {
    return options.fs_offset + block * flash.sector_size + off;
}

fn bdRead(_: [*c]const c.struct_lfs_config, block: c.lfs_block_t, off: c.lfs_off_t, buffer: ?*anyopaque, size: c.lfs_size_t) callconv(.c) c_int {
    const dst: [*]u8 = @ptrCast(buffer.?);
    const at = address(block, off);
    if (@intFromPtr(dst) % 4 == 0) {
        flash.read(at, dst[0..size]) catch return c.LFS_ERR_IO;
        return 0;
    }
    var done: u32 = 0;
    while (done < size) {
        const n = @min(bounce.len, size - done);
        flash.read(at + done, bounce[0..n]) catch return c.LFS_ERR_IO;
        @memcpy(dst[done..][0..n], bounce[0..n]);
        done += n;
    }
    return 0;
}

fn bdProg(_: [*c]const c.struct_lfs_config, block: c.lfs_block_t, off: c.lfs_off_t, buffer: ?*const anyopaque, size: c.lfs_size_t) callconv(.c) c_int {
    used_blocks = null;
    const src: [*]const u8 = @ptrCast(buffer.?);
    const at = address(block, off);
    if (@intFromPtr(src) % 4 == 0) {
        flash.write(at, src[0..size]) catch return c.LFS_ERR_IO;
        return 0;
    }
    var done: u32 = 0;
    while (done < size) {
        const n = @min(bounce.len, size - done);
        @memcpy(bounce[0..n], src[done..][0..n]);
        flash.write(at + done, bounce[0..n]) catch return c.LFS_ERR_IO;
        done += n;
    }
    return 0;
}

fn bdErase(_: [*c]const c.struct_lfs_config, block: c.lfs_block_t) callconv(.c) c_int {
    used_blocks = null;
    flash.erase(address(block, 0)) catch return c.LFS_ERR_IO;
    return 0;
}

fn bdSync(_: [*c]const c.struct_lfs_config) callconv(.c) c_int {
    return 0;
}

fn fail(comptime E: type, code: c_int) E {
    const names = .{
        .{ c.LFS_ERR_NOENT, "FileNotFound" },
        .{ c.LFS_ERR_EXIST, "PathAlreadyExists" },
        .{ c.LFS_ERR_NOTDIR, "NotDir" },
        .{ c.LFS_ERR_ISDIR, "IsDir" },
        .{ c.LFS_ERR_NOTEMPTY, "DirNotEmpty" },
        .{ c.LFS_ERR_NOSPC, "NoSpaceLeft" },
        .{ c.LFS_ERR_FBIG, "FileTooBig" },
        .{ c.LFS_ERR_NAMETOOLONG, "NameTooLong" },
        .{ c.LFS_ERR_NOMEM, "SystemResources" },
        .{ c.LFS_ERR_NOMEM, "ProcessFdQuotaExceeded" },
        .{ c.LFS_ERR_IO, "InputOutput" },
        .{ c.LFS_ERR_CORRUPT, "InputOutput" },
    };
    inline for (names) |n| {
        if (comptime has(E, n[1])) if (code == n[0]) return @field(anyerror, n[1]);
    }
    if (comptime has(E, "Unexpected")) return error.Unexpected;
    if (comptime has(E, "InputOutput")) return error.InputOutput;
    @compileError("no fallback error in " ++ @typeName(E));
}

fn has(comptime E: type, comptime name: []const u8) bool {
    for (@typeInfo(E).error_set.error_names.?) |e| if (std.mem.eql(u8, e, name)) return true;
    return false;
}

fn dirOf(dir: Io.Dir) ?*Dir {
    if (dir.handle == root.handle) return &root_dir;
    const i = std.math.cast(usize, dir.handle - dir_base) orelse return null;
    if (i >= dirs.len or !dirs[i].open) return null;
    return &dirs[i];
}

fn fileOf(file: Io.File) ?*File {
    const i = std.math.cast(usize, file.handle - file_base) orelse return null;
    if (i >= files.len or !files[i].open) return null;
    return &files[i];
}

/// `sub` under `dir`, 0-terminated in `buf`; null if it doesn't fit.
fn resolve(buf: *[path_max]u8, dir: Io.Dir, sub: []const u8) ?[:0]const u8 {
    const base = if (sub.len > 0 and sub[0] == '/') "" else (dirOf(dir) orelse return null).path();
    return join(buf, base, sub);
}

fn join(buf: *[path_max]u8, base: []const u8, sub: []const u8) ?[:0]const u8 {
    return std.mem.printSentinel(buf, "{s}/{s}", .{ base, sub }, 0) catch null;
}

pub fn dirOpenDir(_: ?*anyopaque, dir: Io.Dir, sub: []const u8, _: Io.Dir.OpenOptions) Io.Dir.OpenError!Io.Dir {
    const E = Io.Dir.OpenError;
    if (!mounted) return error.FileNotFound;
    mutex.lock();
    defer mutex.unlock();
    var buf: [path_max]u8 = undefined;
    const path = resolve(&buf, dir, sub) orelse return fail(E, c.LFS_ERR_NAMETOOLONG);
    var info: c.struct_lfs_info = undefined;
    const rc = c.lfs_stat(&lfs, path, &info);
    if (rc < 0) return fail(E, rc);
    if (info.type != c.LFS_TYPE_DIR) return error.NotDir;
    for (&dirs, 0..) |*d, i| if (!d.open) {
        d.* = .{ .open = true, .path_len = path.len };
        @memcpy(d.path_buf[0..path.len], path);
        return .{ .handle = dir_base + @as(Io.Dir.Handle, @intCast(i)) };
    };
    return fail(E, c.LFS_ERR_NOMEM);
}

pub fn dirClose(_: ?*anyopaque, list: []const Io.Dir) void {
    mutex.lock();
    defer mutex.unlock();
    for (list) |dir| {
        if (dir.handle == root.handle) continue;
        const d = dirOf(dir) orelse continue;
        if (d.iter) |*it| _ = c.lfs_dir_close(&lfs, it);
        d.* = .{};
    }
}

pub fn dirCreateDir(_: ?*anyopaque, dir: Io.Dir, sub: []const u8, _: Io.Dir.Permissions) Io.Dir.CreateDirError!void {
    const E = Io.Dir.CreateDirError;
    if (!mounted) return error.FileNotFound;
    mutex.lock();
    defer mutex.unlock();
    var buf: [path_max]u8 = undefined;
    const path = resolve(&buf, dir, sub) orelse return fail(E, c.LFS_ERR_NAMETOOLONG);
    const rc = c.lfs_mkdir(&lfs, path);
    if (rc < 0) return fail(E, rc);
}

pub fn dirCreateDirPath(_: ?*anyopaque, dir: Io.Dir, sub: []const u8, _: Io.Dir.Permissions) Io.Dir.CreateDirPathError!Io.Dir.CreatePathStatus {
    const E = Io.Dir.CreateDirPathError;
    if (!mounted) return error.FileNotFound;
    mutex.lock();
    defer mutex.unlock();
    var buf: [path_max]u8 = undefined;
    const path = resolve(&buf, dir, sub) orelse return fail(E, c.LFS_ERR_NAMETOOLONG);
    var status: Io.Dir.CreatePathStatus = .existed;
    var end: usize = 1;
    while (end <= path.len) : (end += 1) {
        if (end < path.len and path[end] != '/') continue;
        const saved = buf[end];
        buf[end] = 0;
        defer buf[end] = saved;
        const rc = c.lfs_mkdir(&lfs, @ptrCast(path.ptr));
        if (rc == 0) status = .created else if (rc != c.LFS_ERR_EXIST) return fail(E, rc);
    }
    return status;
}

pub fn dirCreateDirPathOpen(userdata: ?*anyopaque, dir: Io.Dir, sub: []const u8, permissions: Io.Dir.Permissions, opts: Io.Dir.OpenOptions) Io.Dir.CreateDirPathOpenError!Io.Dir {
    _ = try dirCreateDirPath(userdata, dir, sub, permissions);
    return dirOpenDir(userdata, dir, sub, opts);
}

pub fn dirStat(_: ?*anyopaque, _: Io.Dir) Io.Dir.StatError!Io.Dir.Stat {
    return stat(.directory, 0);
}

pub fn dirStatFile(_: ?*anyopaque, dir: Io.Dir, sub: []const u8, _: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
    const E = Io.Dir.StatFileError;
    if (!mounted) return error.FileNotFound;
    mutex.lock();
    defer mutex.unlock();
    var buf: [path_max]u8 = undefined;
    const path = resolve(&buf, dir, sub) orelse return fail(E, c.LFS_ERR_NAMETOOLONG);
    var info: c.struct_lfs_info = undefined;
    const rc = c.lfs_stat(&lfs, path, &info);
    if (rc < 0) return fail(E, rc);
    return stat(if (info.type == c.LFS_TYPE_DIR) .directory else .file, info.size);
}

pub fn dirAccess(userdata: ?*anyopaque, dir: Io.Dir, sub: []const u8, _: Io.Dir.AccessOptions) Io.Dir.AccessError!void {
    _ = dirStatFile(userdata, dir, sub, .{}) catch |err| return switch (err) {
        error.FileNotFound => error.FileNotFound,
        error.NameTooLong => error.NameTooLong,
        else => error.Unexpected,
    };
}

fn stat(kind: Io.File.Kind, size: u64) Io.File.Stat {
    return .{
        .inode = 0,
        .nlink = 0,
        .size = size,
        .permissions = .default_file,
        .kind = kind,
        .atime = null,
        .mtime = .zero,
        .ctime = .zero,
        .block_size = flash.sector_size,
    };
}

pub fn dirCreateFile(_: ?*anyopaque, dir: Io.Dir, sub: []const u8, opts: Io.Dir.CreateFileOptions) Io.File.OpenError!Io.File {
    var flags: c_int = c.LFS_O_CREAT | (if (opts.read) c.LFS_O_RDWR else c.LFS_O_WRONLY);
    if (opts.truncate) flags |= c.LFS_O_TRUNC;
    if (opts.exclusive) flags |= c.LFS_O_EXCL;
    return open(dir, sub, flags);
}

pub fn dirOpenFile(_: ?*anyopaque, dir: Io.Dir, sub: []const u8, opts: Io.Dir.OpenFileOptions) Io.File.OpenError!Io.File {
    return open(dir, sub, switch (opts.mode) {
        .read_only => c.LFS_O_RDONLY,
        .write_only => c.LFS_O_WRONLY,
        .read_write => c.LFS_O_RDWR,
    });
}

fn open(dir: Io.Dir, sub: []const u8, flags: c_int) Io.File.OpenError!Io.File {
    const E = Io.File.OpenError;
    if (!mounted) return error.FileNotFound;
    mutex.lock();
    defer mutex.unlock();
    var buf: [path_max]u8 = undefined;
    const path = resolve(&buf, dir, sub) orelse return fail(E, c.LFS_ERR_NAMETOOLONG);
    for (&files, 0..) |*f, i| if (!f.open) {
        f.cfg = std.mem.zeroes(c.struct_lfs_file_config);
        f.cfg.buffer = &f.buf;
        const rc = c.lfs_file_opencfg(&lfs, &f.file, path, flags, &f.cfg);
        if (rc < 0) return fail(E, rc);
        f.open = true;
        return .{ .handle = file_base + @as(Io.File.Handle, @intCast(i)), .flags = .{ .nonblocking = false } };
    };
    return fail(E, c.LFS_ERR_NOMEM);
}

/// A file under a random name beside `dest`, which `File.Atomic.replace` renames over
/// it: LittleFS renames atomically. As std does without O_TMPFILE.
pub fn dirCreateFileAtomic(userdata: ?*anyopaque, dir: Io.Dir, dest: []const u8, opts: Io.Dir.CreateFileAtomicOptions) Io.Dir.CreateFileAtomicError!Io.File.Atomic {
    const E = Io.Dir.CreateFileAtomicError;
    const dirname = Io.Dir.path.dirname(dest);
    const close_parent = dirname != null;
    var parent = dir;
    if (dirname) |name| {
        if (opts.make_path) _ = dirCreateDirPath(userdata, dir, name, .default_dir) catch |err| return narrow(E, err);
        parent = dirOpenDir(userdata, dir, name, .{}) catch |err| return narrow(E, err);
    }
    errdefer if (close_parent) dirClose(userdata, &.{parent});
    while (true) {
        const name: u64 = @as(u64, hal.rng.random_u32()) << 32 | hal.rng.random_u32();
        const file = dirCreateFile(userdata, parent, &std.fmt.hex(name), .{ .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return narrow(E, err),
        };
        return .{
            .file = file,
            .file_basename_hex = name,
            .dest_sub_path = Io.Dir.path.basename(dest),
            .file_open = true,
            .file_exists = true,
            .close_dir_on_deinit = close_parent,
            .dir = parent,
        };
    }
}

fn narrow(comptime E: type, err: anyerror) E {
    inline for (@typeInfo(E).error_set.error_names.?) |name| {
        if (err == @field(anyerror, name)) return @field(anyerror, name);
    }
    return error.Unexpected;
}

pub fn dirDeleteFile(_: ?*anyopaque, dir: Io.Dir, sub: []const u8) Io.Dir.DeleteFileError!void {
    return remove(Io.Dir.DeleteFileError, dir, sub);
}

pub fn dirDeleteDir(_: ?*anyopaque, dir: Io.Dir, sub: []const u8) Io.Dir.DeleteDirError!void {
    return remove(Io.Dir.DeleteDirError, dir, sub);
}

fn remove(comptime E: type, dir: Io.Dir, sub: []const u8) E!void {
    if (!mounted) return error.FileNotFound;
    mutex.lock();
    defer mutex.unlock();
    var buf: [path_max]u8 = undefined;
    const path = resolve(&buf, dir, sub) orelse return fail(E, c.LFS_ERR_NAMETOOLONG);
    const rc = c.lfs_remove(&lfs, path);
    if (rc < 0) return fail(E, rc);
}

pub fn dirRename(_: ?*anyopaque, old_dir: Io.Dir, old_sub: []const u8, new_dir: Io.Dir, new_sub: []const u8) Io.Dir.RenameError!void {
    const E = Io.Dir.RenameError;
    if (!mounted) return error.FileNotFound;
    mutex.lock();
    defer mutex.unlock();
    var old_buf: [path_max]u8 = undefined;
    var new_buf: [path_max]u8 = undefined;
    const old = resolve(&old_buf, old_dir, old_sub) orelse return fail(E, c.LFS_ERR_NAMETOOLONG);
    const new = resolve(&new_buf, new_dir, new_sub) orelse return fail(E, c.LFS_ERR_NAMETOOLONG);
    const rc = c.lfs_rename(&lfs, old, new);
    if (rc < 0) return fail(E, rc);
}

pub fn dirRead(_: ?*anyopaque, reader: *Io.Dir.Reader, entries: []Io.Dir.Entry) Io.Dir.Reader.Error!usize {
    const E = Io.Dir.Reader.Error;
    if (!mounted or reader.state == .finished) return 0;
    mutex.lock();
    defer mutex.unlock();
    const d = dirOf(reader.dir) orelse return error.Unexpected;
    if (reader.state == .reset) {
        if (d.iter) |*it| _ = c.lfs_dir_close(&lfs, it);
        d.iter = std.mem.zeroes(c.lfs_dir_t);
        d.pending = null;
        var buf: [path_max]u8 = undefined;
        const path = join(&buf, d.path(), "") orelse return error.Unexpected;
        const rc = c.lfs_dir_open(&lfs, &d.iter.?, path);
        if (rc < 0) {
            d.iter = null;
            return fail(E, rc);
        }
        reader.state = .reading;
        reader.index = 0;
    }
    // Names live in `reader.buffer` until the next call.
    var used: usize = 0;
    var n: usize = 0;
    while (n < entries.len) {
        var info: c.struct_lfs_info = undefined;
        if (d.pending) |p| {
            info = p;
            d.pending = null;
        } else {
            const rc = c.lfs_dir_read(&lfs, &d.iter.?, &info);
            if (rc < 0) return fail(E, rc);
            if (rc == 0) {
                _ = c.lfs_dir_close(&lfs, &d.iter.?);
                d.iter = null;
                reader.state = .finished;
                break;
            }
        }
        const name = std.mem.sliceTo(&info.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        if (used + name.len > reader.buffer.len) {
            d.pending = info;
            break;
        }
        @memcpy(reader.buffer[used..][0..name.len], name);
        entries[n] = .{ .name = reader.buffer[used..][0..name.len], .kind = if (info.type == c.LFS_TYPE_DIR) .directory else .file, .inode = 0 };
        used += name.len;
        n += 1;
    }
    return n;
}

pub fn fileStat(_: ?*anyopaque, file: Io.File) Io.File.StatError!Io.File.Stat {
    return stat(.file, try fileSize(Io.File.StatError, file));
}

pub fn fileLength(_: ?*anyopaque, file: Io.File) Io.File.LengthError!u64 {
    return fileSize(Io.File.LengthError, file);
}

fn fileSize(comptime E: type, file: Io.File) E!u64 {
    const f = fileOf(file) orelse return error.Unexpected;
    mutex.lock();
    defer mutex.unlock();
    const size = c.lfs_file_size(&lfs, &f.file);
    if (size < 0) return fail(E, size);
    return @intCast(size);
}

pub fn fileClose(_: ?*anyopaque, list: []const Io.File) void {
    mutex.lock();
    defer mutex.unlock();
    for (list) |file| if (fileOf(file)) |f| {
        _ = c.lfs_file_close(&lfs, &f.file);
        f.open = false;
    };
}

pub fn fileSync(_: ?*anyopaque, file: Io.File) Io.File.SyncError!void {
    const f = fileOf(file) orelse return error.InputOutput;
    mutex.lock();
    defer mutex.unlock();
    const rc = c.lfs_file_sync(&lfs, &f.file);
    if (rc < 0) return fail(Io.File.SyncError, rc);
}

pub fn fileSetLength(_: ?*anyopaque, file: Io.File, len: u64) Io.File.SetLengthError!void {
    const f = fileOf(file) orelse return error.Unexpected;
    mutex.lock();
    defer mutex.unlock();
    const rc = c.lfs_file_truncate(&lfs, &f.file, std.math.cast(c.lfs_off_t, len) orelse return error.FileTooBig);
    if (rc < 0) return fail(Io.File.SetLengthError, rc);
}

pub fn fileSeekTo(_: ?*anyopaque, file: Io.File, offset: u64) Io.File.SeekError!void {
    return seek(file, std.math.cast(c.lfs_soff_t, offset) orelse return error.Unseekable, c.LFS_SEEK_SET);
}

pub fn fileSeekBy(_: ?*anyopaque, file: Io.File, offset: i64) Io.File.SeekError!void {
    return seek(file, std.math.cast(c.lfs_soff_t, offset) orelse return error.Unseekable, c.LFS_SEEK_CUR);
}

fn seek(file: Io.File, offset: c.lfs_soff_t, whence: c_int) Io.File.SeekError!void {
    const f = fileOf(file) orelse return error.Unseekable;
    mutex.lock();
    defer mutex.unlock();
    const rc = c.lfs_file_seek(&lfs, &f.file, offset, whence);
    if (rc < 0) return fail(Io.File.SeekError, rc);
}

pub fn fileReadPositional(_: ?*anyopaque, file: Io.File, data: []const []u8, offset: u64) Io.File.ReadPositionalError!usize {
    const E = Io.File.ReadPositionalError;
    const f = fileOf(file) orelse return error.Unexpected;
    mutex.lock();
    defer mutex.unlock();
    try seekLocked(E, f, offset);
    return read(E, f, data);
}

pub fn fileWritePositional(_: ?*anyopaque, file: Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) Io.File.WritePositionalError!usize {
    const E = Io.File.WritePositionalError;
    const f = fileOf(file) orelse return error.Unexpected;
    mutex.lock();
    defer mutex.unlock();
    try seekLocked(E, f, offset);
    return write(E, f, header, data, splat);
}

fn seekLocked(comptime E: type, f: *File, offset: u64) E!void {
    const rc = c.lfs_file_seek(&lfs, &f.file, std.math.cast(c.lfs_soff_t, offset) orelse return error.Unseekable, c.LFS_SEEK_SET);
    if (rc < 0) return fail(E, rc);
}

pub fn readStreaming(o: Io.Operation.FileReadStreaming) Io.Operation.FileReadStreaming.Error!usize {
    const E = Io.Operation.FileReadStreaming.Error;
    const f = fileOf(o.file) orelse return error.InputOutput;
    mutex.lock();
    defer mutex.unlock();
    const n = try read(E, f, o.data);
    if (n == 0 and total(o.data) > 0) return error.EndOfStream;
    return n;
}

pub fn writeStreaming(o: Io.Operation.FileWriteStreaming) Io.Operation.FileWriteStreaming.Error!usize {
    const f = fileOf(o.file) orelse return error.InputOutput;
    mutex.lock();
    defer mutex.unlock();
    return write(Io.Operation.FileWriteStreaming.Error, f, o.header, o.data, o.splat);
}

fn total(data: []const []u8) usize {
    var n: usize = 0;
    for (data) |d| n += d.len;
    return n;
}

fn read(comptime E: type, f: *File, data: []const []u8) E!usize {
    var n: usize = 0;
    for (data) |buf| {
        if (buf.len == 0) continue;
        const rc = c.lfs_file_read(&lfs, &f.file, buf.ptr, @intCast(buf.len));
        if (rc < 0) return fail(E, @intCast(rc));
        n += @intCast(rc);
        if (rc < buf.len) break;
    }
    return n;
}

fn write(comptime E: type, f: *File, header: []const u8, data: []const []const u8, splat: usize) E!usize {
    const fileWrite = struct {
        fn call(file: *File, bytes: []const u8) E!usize {
            if (bytes.len == 0) return 0;
            const rc = c.lfs_file_write(&lfs, &file.file, bytes.ptr, @intCast(bytes.len));
            if (rc < 0) return fail(E, @intCast(rc));
            return @intCast(rc);
        }
    }.call;
    return writeSplat(E, f, fileWrite, header, data, splat);
}

// LittleFS's path parsing needs these; foundation libc lacks them.
export fn strspn(s: [*:0]const u8, accept: [*:0]const u8) usize {
    var n: usize = 0;
    while (s[n] != 0 and std.mem.findScalar(u8, std.mem.span(accept), s[n]) != null) n += 1;
    return n;
}

export fn strcspn(s: [*:0]const u8, reject: [*:0]const u8) usize {
    var n: usize = 0;
    while (s[n] != 0 and std.mem.findScalar(u8, std.mem.span(reject), s[n]) == null) n += 1;
    return n;
}

/// The SPI flash, through the ROM's functions. They run from RAM with interrupts
/// off: while the flash is busy it can't feed the code cache.
pub const flash = struct {
    pub const size = @import("../chip.zig").flash_size;
    pub const sector_size = 4096;

    /// `offset`, `buf.ptr` and `buf.len` must be 4-byte aligned.
    fn read(offset: u32, buf: []u8) error{Flash}!void {
        return locked(readRam, .{ offset, buf });
    }

    fn erase(offset: u32) error{Flash}!void {
        return locked(eraseRam, .{offset});
    }

    /// To erased flash only, aligned as for `read`.
    fn write(offset: u32, data: []const u8) error{Flash}!void {
        return locked(writeRam, .{ offset, data });
    }

    fn locked(comptime function: anytype, args: anytype) error{Flash}!void {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (@call(.never_inline, function, args) != 0) return error.Flash;
    }

    fn readRam(offset: u32, buf: []u8) linksection(".ram_text") c_int {
        configure();
        return rom.esp_rom_spiflash_read(offset, @ptrCast(@alignCast(buf.ptr)), @intCast(buf.len));
    }

    fn eraseRam(offset: u32) linksection(".ram_text") c_int {
        configure();
        return rom.esp_rom_spiflash_erase_sector(offset / sector_size);
    }

    fn writeRam(offset: u32, data: []const u8) linksection(".ram_text") c_int {
        configure();
        return rom.esp_rom_spiflash_write(offset, @ptrCast(@alignCast(data.ptr)), @intCast(data.len));
    }

    /// The ROM assumes a 2 MiB chip until told otherwise.
    fn configure() linksection(".ram_text") void {
        _ = rom.esp_rom_spiflash_config_param(0, size, 64 * 1024, sector_size, 256, 0xFFFF);
    }

    const rom = struct {
        extern fn esp_rom_spiflash_config_param(id: u32, size: u32, block: u32, sector: u32, page: u32, status_mask: u32) callconv(.c) c_int;
        extern fn esp_rom_spiflash_erase_sector(sector: u32) callconv(.c) c_int;
        extern fn esp_rom_spiflash_write(dest: u32, src: *const u32, len: u32) callconv(.c) c_int;
        extern fn esp_rom_spiflash_read(src: u32, dest: *u32, len: u32) callconv(.c) c_int;
    };
};
