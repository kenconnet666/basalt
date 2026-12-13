// f16 / bf16 / f80 / f128 的检查：只往不丢信息的一边隐式转（f16 和 bf16 谁也装不下谁）、常量要装得下、
// 向量不收 f80、编译期的 f80 / f128 只认 f64 装得下的值（syntax.md 第 2 节）
// #stage0: skip C++ 版的第 0 级不认这几个类型

fn mix(h: f16, b: bf16, x: f80, q: f128) void {
    _ = h + b; // #error(S008): f16 and bf16 don't mix
    const ok: f32 = h; // 不丢信息：隐式
    const ok2: f128 = x;
    const no: f16 = ok; // #error(S002): expected f16, found f32
    _ = .{ ok2, no, q };
}

fn literals() void {
    const too_big: f16 = 70000.0; // #error(S007): doesn't fit in f16 (its largest value is 65504)
    const fine: f16 = 65504.0;
    const bf_big: bf16 = 1e39; // #error(S007): doesn't fit in bf16
    _ = .{ too_big, fine, bf_big };
}

fn vectors(v: #Vector(4, f80)) void { // #error(S002): can't hold f80
    _ = v;
}

fn as_f80() f80 {
    const n: u64 = 0xffff_ffff_ffff_ffff;
    return n as f80;
}

fn at_compile_time() void {
    const third: f128 = 1.0;
    const exact = comptime (third * 4.0);
    const inexact = comptime (third / 3.0); // #error(S028): needs more precision than an f64
    const from_int = comptime as_f80(); // #error(S028): needs more precision than an f64
    _ = .{ exact, inexact, from_int };
}

fn exact_constants() void {
    const inf = 1.0 / 0.0; // #error(S007): division by zero
    const nope = 1e100001; // #error(L003): exponent is beyond
    const big: f64 = 1e400; // #error(S007): doesn't fit in f64
    _ = .{ inf, nope, big };
}
