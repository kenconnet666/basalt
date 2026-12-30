// #output: hi there|a "b" c|3
// #not: wasm32（起不了子进程）
// process.shell：一整行交给系统的命令行——管道、引号、&&、退出码；别的选项照旧添
import builtin;
import std.core.mem;
import std.io;
import std.io.process;

pub fn main() !void {
    const a = mem.c_allocator();
    const fs = io.blocking();
    const windows = builtin.os == .windows;
    var one = try process.run(fs, a, process.shell("echo hi there&& exit 0"));
    defer one.deinit(a);
    var two = try process.run(fs, a, process.shell(if (windows) "echo a \"b\" c" else "echo 'a \"b\" c' | cat"));
    defer two.deinit(a);
    var tmp = try io.TempDir.create(a, "shell");
    defer tmp.deinit();
    var three = try process.run(fs, a, .{ ..process.shell("echo x> made.txt&& exit 3"), .cwd = tmp.path });
    defer three.deinit(a);
    const made = io.path.join(a, tmp.path, "made.txt");
    defer mem.free(a, made);
    if (!io.exists(fs, made)) return error.not_found;
    io.println($"{one.stdout.trim()}|{two.stdout.trim()}|{three.code}");
}
