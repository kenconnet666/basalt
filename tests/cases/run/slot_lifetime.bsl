// 块里的栈槽离开块就能让给别的用（release 档标 llvm.lifetime）：各种出入口上值都还对
// #output: 1939 1659 4432
// #output: 16620 831
// #output: 1939 29362
// #release
import std.io;

const Big = struct { a: [24]i64, n: usize };

fn make(n: usize) Big {
    var b = Big{ .a = #zero([24]i64), .n };
    for *x, i in &b.a, [0..) { x.* = (i * n) as i64; }
    return b;
}

fn sum(b: *const Big) i64 {
    var s: i64 = b.n as i64;
    for x in b.a { s += x; }
    return s;
}

// 各支的临时值、局部变量不同时活着
fn arms(k: u32, n: usize) i64 {
    switch (k) {
        0 => {
            const x = make(n);
            const y = make(n + 1);
            return sum(&x) + sum(&y);
        },
        1 => {
            var x = make(n);
            x = Big{ .a = x.a, .n = sum(&x) as usize }; // 右边读左边
            return sum(&x);
        },
        else => {
            const p = &make(n + 2); // 临时值活到块结束
            const q = &make(n + 3);
            return sum(p) * 2 + sum(q);
        },
    }
}

// break、continue、defer 从块中间出去
fn loops(n: usize) i64 {
    var total: i64 = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const b = make(i);
        defer total += sum(&b);
        if (i % 3 == 0) continue;
        const c = make(i + 1);
        if (i == n - 2) break;
        total += sum(&c);
    }
    return total;
}

fn half(n: usize) !Big {
    if (n % 2 == 1) return error.odd;
    return make(n / 2);
}

// 块当表达式：里面的变量带出来，出错的一支也一样
fn values(n: usize) !i64 {
    var last = make(0);
    for i in [0..n) {
        const b = if (i % 2 == 0) make(i) else half(i) catch |e| switch (e) {
            error.odd => make(100),
        };
        const m = half(i) catch make(7);
        last = if (sum(&b) > sum(&last)) b else m;
    }
    return sum(&last) + sum(&try half(n * 2));
}

pub fn main() !void {
    io.println($"{arms(0, 3)} {arms(1, 3)} {arms(2, 3)}");
    io.println($"{loops(10)} {loops(2)}");
    io.println($"{try values(5)} {try values(6)}");
}
