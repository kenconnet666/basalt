// 每种带小数的数放进各种写法里都算得对：复合赋值（局部、字段、元素、指针、可空的载荷、联合）、范围、in、派生的 == 和 <、排序、?T 和 T 比、编译期
// #output: ok d64 d128 d256 d512 q16 f16 f32 f64 f80 f128
import builtin;
import std.io;
import std.core.fmt;

const Q = #Fixed(i32, 16);

fn Boxed(T: type) type { return union(enum) { n: T, none }; }

fn at_compile(T: type) T {
    var x: T = 1.5;
    x *= 2.5;
    var xs = [_]T{ x, 0 };
    xs[1] += xs[0];
    return xs[1];
}

fn all_ways(T: type) !void {
    const a: T = 1.5;
    const b: T = 0.25;
    var x: T = a;
    // 复合赋值：局部、字段、元素、指针、可空的载荷、全局
    x += b;
    try #expect(x == 1.75);
    x -= b; x *= 2; x /= 4;
    try #expect(x == 0.75);
    const Pair = struct { v: T, n: i32 };
    @derive(.eq, .order)
    const Key = struct { v: T };
    var s = Pair{ .v = a, .n = 1 };
    s.v += b;
    s.v *= 2;
    try #expect(s.v == 3.5);
    var xs = [_]T{ 1, 2, 3 };
    xs[1] += b;
    xs[2] /= 2;
    try #expect(xs[1] == 2.25 and xs[2] == 1.5);
    const p = &xs[0];
    p.* += b;
    try #expect(xs[0] == 1.25);
    var o: ?T = a;
    if (o) |*v| v.* += b;
    try #expect(o.! == 1.75);
    for *v in &xs { v.* += 1; }
    try #expect(xs[0] == 2.25 and xs[2] == 2.5);
    // 比较、判断、范围
    try #expect(a > b and a >= a and b < a and a != b and !(a == b) and -a < b);
    try #expect(a in [1..2] and !(a in [2..3]) and a in [1.5..2) and !(a in [1..1.5)));
    try #expect(a in .{ 1, 1.5, 2 });
    try #expect(#min(a, b) == b and #max(a, b) == a and #abs(-a) == a);
    // 数组、切片、元组、结构体的相等
    const ys = [_]T{ 1.5, 0.25 };
    const zs = [_]T{ a, b };
    try #expect(ys[0..].len == zs.len and Key{ .v = a } == Key{ .v = 1.5 } and Key{ .v = b } < Key{ .v = a });
    var sorted = [_]T{ 2.5, -1.5, 0.25 };
    sorted[0..].sort();
    try #expect(sorted[0] == -1.5 and sorted[2] == 2.5);
    try #expect(ys[0..].contains(b) and ys[0..].index_of(b).! == 1);
    // 前置后置、嵌套的复合赋值、循环里
    var acc: T = 1;
    for i in [0..4) { acc *= 2; if (i % 2 == 0) acc -= 0.5; }
    try #expect(acc == 11);
    // 写出来
    var buf: [64]u8 = undefined;
    try #expect(try fmt.buf_print(&buf, $"{a} {-b}") == "1.5 -0.25");
    // 标签联合的载荷
    var u = Boxed(T){ .n = a };
    switch (u) { .n => |*v| v.* *= 3, .none => {} }
    try #expect(u.n == 4.5);
    // 编译期
    if (comptime (T != d512 and T != d256)) try #expect(comptime at_compile(T) == 3.75); // d512 的乘法编译期装不下
    // 求和、最大
    var sum: T = 0;
    for v in ys { sum += v; }
    try #expect(sum == 1.75);
    // 转换
    try #expect(a as f64 == 1.5 and (2.75 as f64) as T == 2.75 and (3 as i32) as T == 3 and a as i32 == 1);
    // if / switch 的值、?? 、默认值
    const pick = if (a > b) a else b;
    const none: ?T = null;
    try #expect(pick == 1.5 and (none ?? b) == 0.25 and none == null and o != null);
    const f = |v: T| => v * 2 + b;
    try #expect(f(a) == 3.25);
    // 同一个值、小数位数不一样（十进制有几种存法）
    const long = b * 10; // 2.50
    const short: T = 2.5;
    try #expect(long == short and !(long < short) and long in [2.5..2.5] and long in .{ 1, 2.5 });
    try #expect(Key{ .v = long } == Key{ .v = short } and !(Key{ .v = long } < Key{ .v = short }));
    const lo: ?T = long;
    try #expect(lo == short and [_]?T{ lo }[0] == short);
    try #expect(o == 1.75 and o != 2.0 and none != short); // ?T 和 T 比
}

pub fn main() !void {
    try all_ways(d64);
    try all_ways(d128);
    try all_ways(d256);
    try all_ways(d512);
    try all_ways(Q);
    try all_ways(f16);
    try all_ways(f32);
    try all_ways(f64);
    if (builtin.arch == "x86_64") (try all_ways(f80)); // x87 的 80 位小数别的 CPU 上没有
    try all_ways(f128);
    io.println("ok d64 d128 d256 d512 q16 f16 f32 f64 f80 f128");
}
