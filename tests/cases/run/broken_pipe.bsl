// 往已经退了的子进程的标准输入写：拿到 error.broken_pipe，自己不被 SIGPIPE 杀掉；
// 自己的标准输出断了（程序 | head）照旧安静地结束，不接着算
// #output: broken_pipe
// #output: endless: stopped
// #not: wasm32（起不了子进程）
import std.core.mem;
import std.io;
import std.io.process;

fn child(what: []const u8) void {
    if (what == "leave") return; // 不读标准输入就走
    while (true) { io.println("y"); } // what == "endless"
}

pub fn main() !void {
    const a = mem.c_allocator();
    var args = try process.args(a);
    defer args.deinit(a);
    if (args.list.len > 1) return child(args.list[1]);
    const exe = (try process.exe_path(a)).!;
    defer mem.free(a, exe);
    const fs = io.blocking();

    var gone = try process.spawn(fs, .{ .argv = &.{ exe, "leave" }, .stdin = .pipe });
    const to = gone.stdin.!;
    gone.stdin = null;
    _ = gone.wait(fs);
    const big = #splat([4096]u8, 'x');
    const said = for_ever(to, fs, &big);
    to.close(fs);
    io.println($"{said}");

    var endless = try process.spawn(fs, .{ .argv = &.{ exe, "endless" }, .stdout = .pipe });
    var few: [100]u8 = undefined;
    _ = try endless.stdout.!.read(fs, &few);
    endless.stdout.!.close(fs);
    endless.stdout = null;
    _ = endless.wait(fs); // 没停的话卡在这里，超时算不过
    io.println("endless: stopped");
}

// 一直写到出错
fn for_ever(to: io.File, fs: io.Io, data: []const u8) anyerror {
    while (true) { to.write_all(fs, data) catch |e| return e; }
}
