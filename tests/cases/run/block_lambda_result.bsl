// 语句块的 lambda 推返回类型：没有带值的 return 是 void，有的照它；几个 return 一个可空就是可空，null 也算；嵌套的各归各
// #output: void 5
// #output: value 12
// #output: optional 7 none
// #output: null 4 none
// #output: capture 3 nested 21
// #output: typed 9
import std.io;

fn run(f: Fn() $R) R {
    return f();
}

fn with(x: i32, f: Fn(i32) $R) R {
    return f(x);
}

fn half(n: i32) ?i32 {
    return if (n % 2 == 0) n / 2 else null;
}

pub fn main() void {
    var n: i32 = 0;
    run(|| => { n += 5; });
    io.println($"void {n}");
    const v = with(6, |x| => { const y = x * 2; return y; });
    io.println($"value {v}");
    io.print("optional");
    for k in ([_]i32{ 14, 3 }) {
        const o = with(k, |x| => { if (x > 100) return x; return half(x); });
        if (o) |x| io.print($" {x}") else io.print(" none");
    }
    io.println("");
    io.print("null");
    for k in ([_]i32{ 4, 0 }) {
        const o = with(k, |x| => { if (x == 0) return null; return x; });
        if (o) |x| io.print($" {x}") else io.print(" none");
    }
    io.println("");
    const c = run(|| => {
        var sum: i32 = 0;
        for i in [0..3) { sum += i as i32; }
        return sum;
    });
    const d = run(|| => {
        const inner = with(10, |x| => { return x + 11; });
        return inner;
    });
    io.println($"capture {c} nested {d}");
    const add = |x: i32, y: i32| => {
        const s = x + y;
        return s;
    };
    io.println($"typed {add(4, 5)}");
}
