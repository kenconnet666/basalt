// 程序写相对路径，斜杠是 /、开头没有 ./（build/tool、tools/x.exe）：两个平台都从现在的文件夹起找（Windows 的 CreateProcess 自己不认正斜杠的）
// #not: wasm32, runner（wasm 没有子进程；模拟器里自己起不了自己）
// #output: child: a b
import std.io;
import std.io.process;
import std.core.mem;
import std.core.fmt;

pub fn main() !void {
    const a = mem.c_allocator();
    var args = try process.args(a);
    defer args.deinit(a);
    if (args.list.len > 1) {
        io.println($"child: {args.list[1]}");
        return;
    }
    const exe = (try process.exe_path(a)).!;
    defer mem.free(a, exe);
    const dir = io.path.parent(exe);
    try process.set_cwd(io.path.parent(dir)); // 上一层：程序写成 文件夹/名字
    const name = fmt.alloc_print(a, $"{io.path.file_name(dir)}/{io.path.file_name(exe)}");
    defer mem.free(a, name);
    var out = try process.run(io.blocking(), a, .{ .argv = &.{ name, "a b" } });
    defer out.deinit(a);
    io.print(out.stdout);
}
