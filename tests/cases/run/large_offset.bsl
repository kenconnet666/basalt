// 32 位 Linux 同样保留 64 位文件偏移。写的是一个稀疏文件，只在头尾各写一个字节。
// #only: linux
// #release
// #output: large offset ok
import std.io;
import std.core.mem;
import std.sys.posix;

// 稀疏文件：头上 17 处一个 'a'，offset 处一个 'b'
fn write_sparse(fs: io.Io, path: []const u8, offset: u64) !void {
    const w = try fs.open(path, .{ .read = true, .write = true, .create = true, .exclusive = true });
    defer fs.close(w);
    if ((try fs.write_at(w, "a", 17)) != 1 or (try fs.write_at(w, "b", offset)) != 1) return error.short_write;
}

pub fn main() !void {
    const a = mem.c_allocator();
    var dir = try io.TempDir.create(a, "basalt-offset");
    defer dir.deinit();
    const path = dir.file(a, "sparse");
    defer mem.free(a, path);
    var fs = io.blocking();
    const offset: u64 = 0x100000011;
    try write_sparse(fs, path, offset);
    if ((try fs.stat(path)).size != offset + 1) return error.wrong_size;
    const f = try fs.open(path, .{ .read = true });
    defer fs.close(f);
    var data: [1]u8 = undefined;
    if ((try fs.read_at(f, &data, 17)) != 1 or data[0] != 'a') return error.overwritten;
    if ((try fs.read_at(f, &data, offset)) != 1 or data[0] != 'b') return error.wrong_offset;
    const fd = f.handle as i32;
    if (posix.lseek(fd, offset as i64, 0) != offset as i64) return error.seek_failed;
    if ((try fs.read(f, &data)) != 1 or data[0] != 'b') return error.wrong_position;
    // 文件尾的页从 4 GiB 开始。若映射偏移被截断，这里会读到文件头的 'a'。
    const base = posix.mmap(null, 4096, 1, 2, fd, 0x100000000); // PROT_READ、MAP_PRIVATE
    if (base == ~(0 as usize)) return error.map_failed;
    defer _ = posix.munmap(base, 4096);
    if (#ptr_from_int([*]const u8, base)[17] != 'b') return error.wrong_page;
    io.println("large offset ok");
}
