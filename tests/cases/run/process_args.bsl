// 本进程的命令行参数和当前目录（std.md 第 3.3 节，io.process.args / cwd / split_command_line）：
// Windows 按 MSVC 运行时的规矩分 GetCommandLineW（和 spawn 拼的反过来），Linux 读运行时记下的 argv
// #test
// #output: ok   命令行参数和当前目录
// #output: 1 passed, 0 failed
// #o2-again: skip 切片和字面量的 == 是 memcmp，第一遍 O2 的末尾才展开成读内存，比较的式子要第二遍才化简（同 run/strings）
import std.io;
import std.core.mem;
import std.core.testing;

test "命令行参数和当前目录" {
    const a = testing.allocator();
    var args = try io.process.args(a);
    #expect(args.list.len >= 1 and args.list[0].len > 0) catch |err| { args.deinit(a); return err; };
    const dir = io.process.cwd(a) catch |err| { args.deinit(a); return err; };
    #expect(dir.len > 0) catch |err| { mem.free(a, dir); args.deinit(a); return err; };
    // MSVC 的规矩（和 spawn 拼的反过来）；两个平台都跑得了
    var s = io.process.split_command_line(a, "\"C:\\Program Files\\x.exe\" a\\\\b \"c d\" e\\\"f \"g\"\"h\" \\\\\"i j\" \"\"") catch |err| { mem.free(a, dir); args.deinit(a); return err; };
    const run_checks: Fn() anyerror!void = || => {
        try #expect(s.list.len == 7);
        try #expect(s.list[0] == "C:\\Program Files\\x.exe");
        try #expect(s.list[1] == "a\\\\b");
        try #expect(s.list[2] == "c d");
        try #expect(s.list[3] == "e\"f");
        try #expect(s.list[4] == "g\"h");
        try #expect(s.list[5] == "\\i j");
        try #expect(s.list[6] == "");
    };
    const result = run_checks();
    s.deinit(a);
    mem.free(a, dir);
    args.deinit(a);
    return result;
}
