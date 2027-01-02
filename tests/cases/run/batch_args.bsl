// 直接起批处理：参数原样到，里面的 & | % " 不会被 cmd 当成命令、变量（CVE-2024-24576，2027-01-01 自己试出来的）
// #only: windows
// #output: [one] ["a b"] [""]
// #output: ["x&echo pwned>bad.txt"] ["a|b"] [""]
// #output: ["%PATH%"] ["""&echo pwned>bad.txt"] [""]
// #output: ["%ERRORLEVEL% x"] ["it's"] [""]
// #output: invalid_argument
// #output: clean
import std.core.mem;
import std.io;
import std.io.process;

pub fn main() !void {
    const fs = io.blocking();
    const a = mem.c_allocator();
    var tmp = try io.TempDir.create(a, "basalt batch");
    defer tmp.deinit();
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    const al = arena.allocator();
    const script = tmp.file(al, "show it.cmd");
    try io.write_file(fs, script, "@echo off\r\necho [%1] [%2] [\"%~3\"]\r\n");
    const run: Fn([]const []const u8) !void = |args| => {
        const argv = mem.alloc(al, []const u8, args.len + 1);
        argv[0] = script;
        mem.copy(argv[1..], args);
        const o = try process.run(fs, al, .{ .argv, .cwd = tmp.path });
        io.println($"{o.stdout.trim()}");
    };
    try run(&.{ "one", "a b" });
    try run(&.{ "x&echo pwned>bad.txt", "a|b" });
    try run(&.{ "%PATH%", "\"&echo pwned>bad.txt" });
    try run(&.{ "%ERRORLEVEL% x", "it's" });
    run(&.{"a\nb"}) catch |e| io.println(#error_name(e));
    io.println(if (io.exists(fs, tmp.file(al, "bad.txt"))) "pwned" else "clean");
}
