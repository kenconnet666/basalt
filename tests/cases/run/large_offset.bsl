// 32 位 Linux 同样保留 64 位文件偏移。写的是一个稀疏文件，只在头尾各写一个字节。
// #only: linux
// #release
// #output: large offset ok
import std.io;
import std.core.mem;
import std.sys.posix;

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var dir = io.TempDir.create(a, "basalt-offset") catch |err| return err;
    const path = dir.file(a, "sparse") catch |err| { dir.deinit(); return err; };
    var fs = io.blocking();
    const offset: u64 = 0x100000011;
    const writer = fs.open(path, .{ .read = true, .write = true, .create = true, .exclusive = true }) catch |err| { mem.free(a, path); dir.deinit(); return err; };
    if ((fs.write_at(writer, "a", 17) catch |err| { fs.close(writer); mem.free(a, path); dir.deinit(); return err; }) != 1 or (fs.write_at(writer, "b", offset) catch |err| { fs.close(writer); mem.free(a, path); dir.deinit(); return err; }) != 1) { fs.close(writer); mem.free(a, path); dir.deinit(); return error.short_write; };
    fs.close(writer);
    if ((fs.stat(path) catch |err| { mem.free(a, path); dir.deinit(); return err; }).size != offset + 1) { mem.free(a, path); dir.deinit(); return error.wrong_size; };
    const f = fs.open(path, .{ .read = true }) catch |err| { mem.free(a, path); dir.deinit(); return err; };
    var data: [1]u8 = undefined;
    if ((fs.read_at(f, &data, 17) catch |err| { fs.close(f); mem.free(a, path); dir.deinit(); return err; }) != 1 or data[0] != 'a') { fs.close(f); mem.free(a, path); dir.deinit(); return error.overwritten; };
    if ((fs.read_at(f, &data, offset) catch |err| { fs.close(f); mem.free(a, path); dir.deinit(); return err; }) != 1 or data[0] != 'b') { fs.close(f); mem.free(a, path); dir.deinit(); return error.wrong_offset; };
    const fd = f.handle as i32;
    if (posix.lseek(fd, offset as i64, 0) != offset as i64) { fs.close(f); mem.free(a, path); dir.deinit(); return error.seek_failed; };
    if ((fs.read(f, &data) catch |err| { fs.close(f); mem.free(a, path); dir.deinit(); return err; }) != 1 or data[0] != 'b') { fs.close(f); mem.free(a, path); dir.deinit(); return error.wrong_position; };
    // 文件尾的页从 4 GiB 开始。若映射偏移被截断，这里会读到文件头的 'a'。
    const base = posix.mmap(null, 4096, 1, 2, fd, 0x100000000); // PROT_READ、MAP_PRIVATE
    if (base == ~(0 as usize)) { fs.close(f); mem.free(a, path); dir.deinit(); return error.map_failed; };
    if (#ptr_from_int([*]const u8, base)[17] != 'b') { _ = posix.munmap(base, 4096); fs.close(f); mem.free(a, path); dir.deinit(); return error.wrong_page; };
    io.println("large offset ok");
    _ = posix.munmap(base, 4096);
    fs.close(f);
    mem.free(a, path);
    dir.deinit();
}
