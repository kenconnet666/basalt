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
    try #expect(got.size == expected.size and got.mode == expected.mode);
    try #expect(got.mtime_ns == expected.mtime_ns and got.reserved == 0);
    const st = try io.blocking().stat(path);
    try #expect(st.size == got.size and st.modified_ns == got.mtime_ns);
    try #expect(st.is_dir == (got.mode & 0o170000 == 0o040000));
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var dir = try io.TempDir.create(a, "basalt-stat");
    defer dir.deinit();
    const base = try c.dupe_z(a, dir.path);
    defer c.free_z(a, base);
    try compare(base);
    const file = try dir.file(a, "sample");
    defer mem.free(a, file);
    const path = try c.dupe_z(a, file);
    defer c.free_z(a, path);
    const link = try dir.file(a, "link");
    defer mem.free(a, link);
    const alias = try c.dupe_z(a, link);
    defer c.free_z(a, alias);
    const fs = io.blocking();
    try io.write_file(fs, file, "basalt");
    if (symlink("sample", alias.ptr) != 0) return error.link_failed;
    // 对比文件系统实际保存的精度。分别覆盖纪元以前和 2038 年以后的时间戳。
    for ([_]i64{ -1, 2208988800 }) |sec| {
        if (set_mtime(path.ptr, sec) != 0) return error.set_time_failed;
        try compare(path);
        try compare(alias);
    }
    const child = try dir.file(a, "sample/child");
    defer mem.free(a, child);
    try #expect_error(error.not_dir, fs.stat(child));
    try fs.delete(file);
    try #expect_error(error.not_found, fs.stat(link));
    try fs.delete(link);
    io.println("stat abi ok");
}
