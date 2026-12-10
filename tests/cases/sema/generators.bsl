// 生成器的编译期检查（syntax.md 第 19.1 节）：async fn 要返回 co.Gen(T)；yield 只在生成器里、值落到 T 上、
// 不在 defer 里；生成器用 return; 结束（不带值）；async 不和 inline 一起
import std.co;

async fn not_gen() u32 { // #error(S002): an async fn returns a generator 'co.Gen(T)'
    return 1;
}

fn plain() void {
    yield 1; // #error(S013): 'yield' is only inside an async fn that returns a generator
}

async fn returns_value() co.Gen(u32) {
    yield 1;
    return 2; // #error(S002): 'return;' (no value) ends it
}

async fn wrong_type() co.Gen(u32) {
    yield "text"; // #error(S002): expected u32
}

async fn in_defer() co.Gen(u32) {
    defer yield 1; // #error(S013): 'yield' can't be inside a defer block
    yield 2;
}

inline async fn inlined() co.Gen(u32) { // #error(S002): can't be inline
    yield 1;
}

async fn ok() co.Gen(u32) {
    yield 1;
    return;
}

fn use() void {
    var a = not_gen();
    _ = a;
    for (ok()) |x| _ = x;
    plain();
    var b = returns_value();
    b.deinit();
    var c = wrong_type();
    c.deinit();
    var d = in_defer();
    d.deinit();
    var e = inlined();
    e.deinit();
}
