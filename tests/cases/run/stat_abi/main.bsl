// #only: linux,macos,android
// #release
// #output: stat abi ok
import std.core.c;
import std.core.mem;
import std.sys.posix;
import std.io;

extern fn reference_stat(path: [*:0]const u8, size: *u64, modified_ns: *i64, mode: *u32) i32;
extern fn set_mtime(path: [*:0]const u8, sec: i64) i32;
extern fn symlink(target: [*:0]const u8, name: [*:0]const u8) i32;

fn compare(path: [:0]const u8) anyerror!void {
    var expected: posix.Stat = undefined;
    var got: posix.Stat = undefined;
    if (reference_stat(path.ptr, &expected.size, &expected.mtime_ns, &expected.mode) != 0) return error.reference_failed;
    if (posix.stat_path(path.ptr, &got) != 0) return error.stat_failed;
    #expect(got.size == expected.size and got.mode == expected.mode) catch |err| return err;
    #expect(got.mtime_ns == expected.mtime_ns and got.reserved == 0) catch |err| return err;
    const st = io.blocking().stat(path) catch |err| return err;
    #expect(st.size == got.size and st.modified_ns == got.mtime_ns) catch |err| return err;
    #expect(st.is_dir == (got.mode & 0o170000 == 0o040000)) catch |err| return err;
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var dir = io.TempDir.create(a, "basalt-stat") catch |err| return err;
    const base = c.dupe_z(a, dir.path) catch |err| { dir.deinit(); return err; };
    compare(base) catch |err| { c.free_z(a, base); dir.deinit(); return err; };
    const file = dir.file(a, "sample") catch |err| { c.free_z(a, base); dir.deinit(); return err; };
    const path = c.dupe_z(a, file) catch |err| { mem.free(a, file); c.free_z(a, base); dir.deinit(); return err; };
    const link = dir.file(a, "link") catch |err| { c.free_z(a, path); mem.free(a, file); c.free_z(a, base); dir.deinit(); return err; };
    const alias = c.dupe_z(a, link) catch |err| { mem.free(a, link); c.free_z(a, path); mem.free(a, file); c.free_z(a, base); dir.deinit(); return err; };
    const fs = io.blocking();
    io.write_file(fs, file, "basalt") catch |err| { c.free_z(a, alias); mem.free(a, link); c.free_z(a, path); mem.free(a, file); c.free_z(a, base); dir.deinit(); return err; };
    if (symlink("sample", alias.ptr) != 0) { c.free_z(a, alias); mem.free(a, link); c.free_z(a, path); mem.free(a, file); c.free_z(a, base); dir.deinit(); return error.link_failed; };
    // 对比文件系统实际保存的精度。分别覆盖纪元以前和 2038 年以后的时间戳。
    for ([_]i64{ -1, 2208988800 }) |sec| {
        if (set_mtime(path.ptr, sec) != 0) { c.free_z(a, alias); mem.free(a, link); c.free_z(a, path); mem.free(a, file); c.free_z(a, base); dir.deinit(); return error.set_time_failed; };
        compare(path) catch |err| { c.free_z(a, alias); mem.free(a, link); c.free_z(a, path); mem.free(a, file); c.free_z(a, base); dir.deinit(); return err; };
        compare(alias) catch |err| { c.free_z(a, alias); mem.free(a, link); c.free_z(a, path); mem.free(a, file); c.free_z(a, base); dir.deinit(); return err; };
    }
    const child = dir.file(a, "sample/child") catch |err| { c.free_z(a, alias); mem.free(a, link); c.free_z(a, path); mem.free(a, file); c.free_z(a, base); dir.deinit(); return err; };
    const failed_with: ?anyerror = finish: {
        #expect_error(error.not_dir, fs.stat(child)) catch |err| break :finish err;
        fs.delete(file) catch |err| break :finish err;
        #expect_error(error.not_found, fs.stat(link)) catch |err| break :finish err;
        fs.delete(link) catch |err| break :finish err;
        io.println("stat abi ok");
        break :finish null;
    };
    mem.free(a, child);
    c.free_z(a, alias);
    mem.free(a, link);
    c.free_z(a, path);
    mem.free(a, file);
    c.free_z(a, base);
    dir.deinit();
    if (failed_with) |failure| return failure;
}
