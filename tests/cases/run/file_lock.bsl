// 文件锁（std.md 第 3.3 节，File.lock / try_lock / unlock）：整个文件的建议锁；同一个文件打开两次，一份拿着独占锁时
// 另一份拿不到独占的也拿不到共享的，放了以后拿得到；共享锁能有几个
// #output: exclusive held: other exclusive false shared false
// #output: released: other exclusive true
// #output: shared twice true true, exclusive while shared false
import std.io;
import std.io.process;
import std.core.mem;
import std.core.fmt;

pub fn main() !void {
    const a = mem.c_allocator();
    var fs = io.blocking();
    const dir = try process.cwd(a);
    defer mem.free(a, dir);
    const path = fmt.alloc_print(a, $"{dir}/basalt-file-lock-test.tmp");
    defer mem.free(a, path);
    try io.write_file(fs, path, "x");
    defer fs.delete(path) catch {};
    const f1 = try fs.open(path, .{ .read = true, .write = true });
    defer fs.close(f1);
    const f2 = try fs.open(path, .{ .read = true, .write = true });
    defer fs.close(f2);

    try f1.lock(fs, .exclusive);
    const ex = f2.try_lock(fs, .exclusive);
    const sh = f2.try_lock(fs, .shared);
    io.println($"exclusive held: other exclusive {ex} shared {sh}");
    f1.unlock(fs);
    const after = f2.try_lock(fs, .exclusive);
    f2.unlock(fs);
    io.println($"released: other exclusive {after}");

    const s1 = f1.try_lock(fs, .shared);
    const s2 = f2.try_lock(fs, .shared);
    const f3 = try fs.open(path, .{ .read = true });
    defer fs.close(f3);
    const blocked = f3.try_lock(fs, .exclusive);
    f1.unlock(fs);
    f2.unlock(fs);
    io.println($"shared twice {s1} {s2}, exclusive while shared {blocked}");
}
// #not: wasm32（WASI 没有文件锁；放在最后：上面的行号不变）
