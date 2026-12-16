// 同一份检查后的生成器分别交给 LLVM 和自研 x64 恢复函数写出器。
import std.core.co;
import std.io;

async fn series(seed: u64) co.Gen(u64) {
    var current = seed +% 1;
    yield current;
    current +%= 10;
    yield current;
    const twice = current +% current;
    yield twice;
}

pub fn main() anyerror!void {
    var g = series(41);
    const failed_with: ?anyerror = finish: {
    const a = g.next() orelse break :finish error.empty;
    const b = g.next() orelse break :finish error.empty;
    const c = g.next() orelse break :finish error.empty;
    if (g.next() != null) break :finish error.extra;
    io.println($"series {a} {b} {c}");
        break :finish null;
    };
    g.deinit();
    if (failed_with) |failure| return failure;
}
