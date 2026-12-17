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

pub fn main() !void {
    var g = series(41);
    const a = g.next();
    if (a == null) { g.deinit(); return error.empty; }
    const b = g.next();
    if (b == null) { g.deinit(); return error.empty; }
    const c = g.next();
    if (c == null) { g.deinit(); return error.empty; }
    if (g.next() != null) { g.deinit(); return error.extra; };
    io.println($"series {a} {b} {c}");
    g.deinit();
}
