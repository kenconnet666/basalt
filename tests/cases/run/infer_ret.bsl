// Fn(T) $R：结果类型从 lambda 推（syntax.md 第 13 节）——别的参数推出来以后，lambda 的体在调用处试着查一遍得到它的类型
// #output: 42 2 true 11 12
// #output: typeof: 7 0 bool
import std.io;

fn apply(x: $T, f: Fn(T) $R) R {
    return f(x);
}

fn both(xs: []const $T, f: Fn(T) $R) [2]R {
    return .{ f(xs[0]), f(xs[1]) };
}

pub fn main() void {
    const n = apply(21 as i32, |x| => x * 2);
    const s = apply("ab", |t| => t.len);
    const big = apply(3 as u8, |v| => v > 2);
    const nums = [_]u32{ 1, 2 };
    const pair = both(&nums, |v| => v + 10);
    io.println($"{n} {s} {big} {pair[0]} {pair[1]}");
    // #TypeOf(e)：拿类型不求值（next() 不会被调）
    var calls: u32 = 0;
    const same: #TypeOf(next(&calls)) = 7;
    io.println($"typeof: {same} {calls} {#TypeOf(big)}");
}

fn next(c: *u32) u8 {
    c.* += 1;
    return 1;
}
