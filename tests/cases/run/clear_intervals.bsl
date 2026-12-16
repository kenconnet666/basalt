// 区间左、右端独立，do 块退出调用者，括号内 lambda 只退出自己。
// #output: ranges 234 1234 2345 12345
// #output: returns 11 22
// #output: matches 12 20
// #release
import std.io;

inline fn each_positive(xs: []const i32, body: Fn(i32) void) void {
    for x in xs {
        if x > 0 {
            body(x);
        }
    }
}

fn find(xs: []const i32) i32 {
    each_positive(xs) do |x| {
        if x > 10 {
            return x;
        }
    }
    return 0;
}

fn last_match(xs: []const i32) i32 {
    var last: i32 = 0;
    each_positive(xs, |x| {
        if x > 10 {
            last = x;
            return;
        }
    });
    return last;
}

inline fn apply(body: Fn(u32) void) void {
    body(3);
}

fn outside() u32 {
    apply() do |x| {
        if x == 3 {
            return 11;
        }
    }
    return 22;
}

fn inside() u32 {
    apply(|x| {
        if x == 3 {
            return;
        }
    });
    return 22;
}

inline fn with_cleanup(count: *u32, body: Fn() void) void {
    defer count.* += 1;
    body();
    if (count.* == 0) return;
    count.* += 10;
}

fn cleaned(count: *u32) u32 {
    with_cleanup(count) do {
        return 33;
    }
    return 44;
}

fn rank(n: i32) u32 {
    return switch n {
        (..0) => 0,
        [0..10) => 1,
        [10..20] => 2,
        (20..) => 3,
    };
}

fn width(a: u8, b: u8) u32 {
    var count: u32 = 0;
    for i in (a..b] {
        count += 1;
        if i == 255 {
            continue;
        }
    }
    return count;
}

pub fn main() !void {
    var a: usize = 0;
    var b: usize = 0;
    var c: usize = 0;
    var d: usize = 0;
    for i in (1..5) {
        a = a * 10 + i;
    }
    for i in [1..5) {
        b = b * 10 + i;
    }
    for i in (1..5] {
        c = c * 10 + i;
    }
    for i in [1..5] {
        d = d * 10 + i;
    }
    io.println($"ranges {a} {b} {c} {d}");
    if a != 234 or b != 1234 or c != 2345 or d != 12345 {
        return error.interval;
    }
    if 1 in (1..5) or 5 not in (1..5] or 1 ∉ [1..5) or 5 ∈ [1..5) {
        return error.membership;
    }
    if 0.5 not in (0.0..1.0) or 0 in (..0) or 0 not in [0..) {
        return error.open;
    }
    if width(253, 255) != 2 or width(255, 255) != 0 or width(8, 5) != 0 {
        return error.wrapped;
    }
    if rank(-5) != 0 or rank(9) != 1 or rank(10) != 2 or rank(20) != 2 or rank(21) != 3 {
        return error.pattern;
    }
    const items = [_]usize{ 1, 2, 3 };
    var total: usize = 0;
    for item in items {
        total += item;
    }
    while total < 7 {
        total += 1;
    }
    if total != 7 {
        return error.loop;
    }
    var count: u32 = 0;
    with_cleanup(&count) do {}
    if count != 1 {
        return error.inline_return;
    }
    count = 0;
    if cleaned(&count) != 33 or count != 1 {
        return error.cleanup;
    }
    io.println($"returns {outside()} {inside()}");
    const numbers = [_]i32{ -2, 3, 12, 20 };
    io.println($"matches {find(&numbers)} {last_match(&numbers)}");
}
