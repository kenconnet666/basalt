// 别的语言里“类型装得下的最大 / 最小的数”“无穷大”的写法：说这里是 num.max_of(T) / math.inf；库里的 max、sqrt 这里是内建
import std.io;
import std.core.math;

pub fn main() void {
    const a: i32 = INT_MAX; // #error(S001): unknown name 'INT_MAX': the largest / smallest value of an integer type is 'num.max_of(T)' / 'num.min_of(T)'
    const b = math.maxInt(u8); // #error(S012): module 'math' has no 'maxInt': the largest / smallest value of an integer type is 'num.max_of(T)'
    const c = i32.max; // #error(S012): i32 has no member 'max': the largest / smallest value of an integer type is 'num.max_of(T)'
    const d = u64.MAX; // #error(S012): u64 has no member 'MAX': the largest / smallest value
    const e = f64.infinity; // #error(S012): f64 has no member 'infinity': write 'math.inf' / 'math.nan' (import std.core.math)
    const f = INFINITY; // #error(S001): unknown name 'INFINITY': write 'math.inf' / 'math.nan'
    const g = #max_value(i32); // #error(S001): unknown builtin '#max_value': the largest / smallest value of an integer type is 'num.max_of(T)'
    const k = math.atan2(1.0, 2.0); // #error(S012): module 'math' has no 'atan2': it's the builtin '#atan2(…)'
    const h = math.max(1, 2); // #error(S012): module 'math' has no 'max': it's the builtin '#max(…)'
    const i = math.sqrt(2.0); // #error(S012): module 'math' has no 'sqrt': it's the builtin '#sqrt(…)'
    const j = math.pie; // #error(S012): module 'math' has no 'pie'; did you mean 'pi'?
    io.println($"{a} {b} {c} {d} {e} {f} {g} {h} {i} {j} {k}");
}
