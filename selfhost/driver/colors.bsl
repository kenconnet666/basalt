//*
命令行的诊断要不要颜色：--color=auto|always|never（哪条命令都能写）；auto（默认）是标准错误接着终端就要，认 NO_COLOR、CLICOLOR_FORCE（io.use_colors）。

入口定一次（settle），结果写进环境变量 BASALT_COLOR：诊断可能是常驻进程打的（那边没有这个终端），测试结果是测试程序打的，都照着它：
always、never 是写明了的；stderr 是没写明、标准错误能要；空的是没写明、不要。
*//

import std.core.mem;
import std.core.collections.{List};
import std.io;
import std.io.process;

/// 从参数、自己的标准错误定下来；给的是去掉了 --color=… 的参数（字还是 argv 的，数组从 a 分配）
pub fn settle(a: mem.Allocator, argv: []const []const u8) []const []const u8 {
    var out = List([]const u8).init(a);
    var how: []const u8 = "auto";
    var ours = true; // -- 后面的是给程序的
    for x in argv {
        if (x == "--") ours = false;
        if (ours and x in .{ "--color=auto", "--color=always", "--color=never" }) how = x["--color=".len..]
        else out.push(x);
    }
    process.set_env("BASALT_COLOR", if (how != "auto") how else if (io.use_colors(.stderr)) "stderr" else "") catch {};
    return out.to_owned_slice();
}

/// 诊断（标准错误）要不要颜色
pub fn on() bool {
    const a = mem.c_allocator();
    const v = (process.env_var(a, "BASALT_COLOR") catch null) ?? return false;
    defer mem.free(a, v);
    return v == "always" or v == "stderr";
}

test "--color 从参数里拿掉、写明了的照它；-- 后面的是给程序的，不动" {
    const a = mem.c_allocator();
    const before = process.env_var(a, "BASALT_COLOR") catch null;
    defer {
        process.set_env("BASALT_COLOR", before) catch {};
        if (before) |x| mem.free(a, x);
    }
    const all = settle(a, &.{ "basalt", "--color=always", "check", "x.bsl" });
    defer mem.free(a, all);
    try #expect(on() and all.len == 3 and all[1] == "check");
    const none = settle(a, &.{ "basalt", "run", "x.bsl", "--color=never", "--", "--color=always" });
    defer mem.free(a, none);
    try #expect(!on() and none.len == 5 and none[4] == "--color=always");
    const odd = settle(a, &.{ "basalt", "check", "--color=blue" }); // 认不得的留着：命令自己报
    defer mem.free(a, odd);
    try #expect(odd.len == 3);
}
