// 函数类型和 lambda（syntax.md 第 13 节）：*fn 是 C 的函数指针，Fn 是函数 + 上下文；具名函数交给 Fn 有转接函数；
// lambda 交给普通函数是单独的 static 函数 + 栈上的上下文，捕获取地址（改外面的变量看得见）；交给 *fn 的不能捕获
// #output: ptr: 7 12
// #output: fn: 7 12
// #output: lambda: 6 big=2
// #output: sort: 1 2 3 5 8
// #output: stored: 30 3
// #output: generic: 10 11 12
// #output: nested: 35 calls=2
import std.io;

fn add(a: i32, b: i32) i32 {
    return a + b;
}

fn mul(a: i32, b: i32) i32 {
    return a * b;
}

fn apply_ptr(f: *fn (i32, i32) i32, a: i32, b: i32) i32 {
    return f(a, b);
}

fn apply(f: Fn(i32, i32) i32, a: i32, b: i32) i32 {
    return f(a, b);
}

fn each(xs: []const i32, f: Fn(i32) void) void {
    for x in xs { f(x); }
}

// 插入排序：比较交给调用方
fn sort(xs: []i32, less: Fn(i32, i32) bool) void {
    for i in [1..xs.len) {
        var k = i;
        while (k > 0 and less(xs[k], xs[k - 1])) : (k -= 1) {
            const t = xs[k];
            xs[k] = xs[k - 1];
            xs[k - 1] = t;
        }
    }
}

const Counter = struct {
    on_tick: Fn(u32) u32,
    ticks: u32 = 0,

    fn tick(self: *Counter) u32 {
        self.ticks += 1;
        return self.on_tick(self.ticks);
    }
};

fn map_all(xs: []$T, f: Fn(T) T) void {
    for *x in xs { x.* = f(x.*); }
}

pub fn main() void {
    io.print($"ptr: {apply_ptr(add, 3, 4)} ");
    const p: *fn (i32, i32) i32 = mul;
    io.println($"{apply_ptr(p, 3, 4)}");

    io.println($"fn: {apply(add, 3, 4)} {apply(|a, b| => a * b, 3, 4)}");

    var sum: i32 = 0;
    var big: u32 = 0;
    const limit: i32 = 1;
    const xs = [_]i32{ 1, 2, 3 };
    each(&xs, |x| => {
        sum += x;
        if (x > limit) big += 1;
    });
    io.println($"lambda: {sum} big={big}");

    var ys = [_]i32{ 5, 2, 8, 1, 3 };
    sort(&ys, |a, b| => a < b);
    io.print("sort:");
    for y in ys {
        io.print($" {y}");
    }
    io.println("");

    var c = Counter{ .on_tick = |n| => n * 10 };
    _ = c.tick();
    _ = c.tick();
    io.println($"stored: {c.tick()} {c.ticks}");

    var zs = [_]u32{ 9, 10, 11 };
    const step: u32 = 1;
    map_all(&zs, |z| => z + step);
    io.print("generic:");
    for z in zs {
        io.print($" {z}");
    }
    io.println("");

    // lambda 里的 lambda 用到最外层的变量：中间那层的上下文也抓它，里层从那里拿指针
    const bias: i32 = 10;
    var calls: u32 = 0;
    const nested = apply(|a, b| => {
        calls += 1;
        return apply(|l, r| => {
            calls += 1;
            return l + r + bias;
        }, a, b * 2);
    }, 5, 10);
    io.println($"nested: {nested} calls={calls}");
}
