// #output: 801
// #output: 830
// #output: 31
// #output: 3 5
// 有自己运算符的类型相减，外面要的是别的类型（天数是 i64）：要的类型不往左边的 if / ?? 里传
import std.core.time;
import std.io;

fn days(c: bool, p: time.Date) i64 {
    return (if (c) p + 400 else p.add_months(1)) - (p - 400);
}

pub fn main() void {
    const p = time.Date.of(2026, 1, 1);
    const n: i64 = (if (p.month == 1) p + 401 else p.add_months(1)) - (p - 400);
    io.println($"{n}");
    const none: ?time.Date = null;
    const m: i64 = (none ?? p.add_months(1)) - (p - 400) + 399;
    io.println($"{m}");
    io.println($"{days(false, p) - 400}");
    const small: i32 = 2;
    const wide: i64 = (if (p.day == 1) small else 7) + 1; // 数照旧
    const other: i64 = (if (p.day == 2) small else 4) + 1;
    io.println($"{wide} {other}");
}
