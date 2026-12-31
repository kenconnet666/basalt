// 前台跑的程序（process.run_foreground）跟着这个进程走：外面只把 outer 强行结束，它起的 inner 也没了（2026-12-31 以前留着没人管）
// #only: windows（POSIX 的 posix_spawn 说不了“跟着父进程走”）
// #output: inner gone: true, outer 9
import std.io;
import std.io.process;
import std.core.mem;
import std.core.fmt;

extern fn OpenProcess(access: u32, inherit: i32, id: u32) ?*anyopaque;
extern fn TerminateProcess(h: ?*anyopaque, code: u32) i32;
extern fn WaitForSingleObject(h: ?*anyopaque, ms: u32) u32;

pub fn main() !void {
    const a = mem.c_allocator();
    var args = try process.args(a);
    defer args.deinit(a);
    const fs = io.blocking();
    const exe = (try process.exe_path(a)).!;
    defer mem.free(a, exe);
    if (args.list.len > 1 and args.list[1] == "inner") {
        io.println($"{process.id()}");
        io.stdout().flush() catch {};
        try fs.sleep(.from_secs(20));
        return;
    }
    if (args.list.len > 1) { _ = try process.run_foreground(fs, .{ .argv = &.{ exe, "inner" } }); return; }
    var c = try process.spawn(fs, .{ .argv = &.{ exe, "outer" }, .stdout = .pipe });
    var buf: [64]u8 = undefined;
    const n = try c.stdout.!.read(fs, &buf);
    const inner = try fmt.parse_int(u32, buf[0..n].trim());
    const h = OpenProcess(0x100000, 0, inner);
    _ = TerminateProcess(#ptr_from_int(*anyopaque, c.handle as usize), 9); // 只结束 outer
    io.println($"inner gone: {WaitForSingleObject(h, 5000) == 0}, outer {c.wait(fs)}");
}
