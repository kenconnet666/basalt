// x.!：取 E!T 的值，出错就停（syntax.md 第 10 节；所有档都查，release 也是）：先打错误返回追踪，再打 panic 的消息和位置，退出码 101
// #exit: 101
// #output: got 42, void ok
// #output: panic: '.!' got error.missing
// #output: at tests/cases/run/unwrap_error.bsl:22
// #release
import std.core.io;

fn find(ok: bool) error{missing}!u32 {
    if (!ok) return error.missing;
    return 42;
}

fn touch(ok: bool) error{missing}!void {
    if (!ok) return error.missing;
}

pub fn main() void {
    const a = find(true).!;
    touch(true).!;
    io.println($"got {a}, void ok");
    const v = find(false).!;
    io.println($"never {v}");
}
