// 生成器（std.core.co，有栈）：体 f(y, args…) 里 try y.put(x) 交出值，next() 跑到下一个 put；先不跑，第一次 next() 才开始；
// #not: wasm32（wasm 不能切栈（有栈协程））
// 直接接 for（循环结束、提前 break 时放掉）；提前放掉挂着的：它停着的 put 返回 error.canceled，体里的 defer 照常做；
// 体返回别的错误：next() 给 null、err() 拿到；参数按值拷进去（造它的函数返回了也能接着用）
// #output: count 0 1 2 3 4 sum 10
// #output: manual 3 2 1 null null
// #output: fib 0 1 1 2 3 5 8 13 21 34
// #output: early 1 2 cleanup 1
// #output: points (0,0) (1,2) (2,4) | lazy 0
// #output: total 45
// #output: walk 3 5 7 9
// #output: failed 1 2 then error.bad
import std.io;
import std.core.co;

fn count(y: *co.Yielder(u32), n: u32) !void {
    for i in [0..n) { try y.put(i as u32); }
}

fn down(y: *co.Yielder(u32), from: u32) !void {
    var i = from;
    while (i > 0) : (i -= 1) { try y.put(i); }
}

fn fib(y: *co.Yielder(u64)) !void {
    var a: u64 = 0;
    var b: u64 = 1;
    while (true) {
        try y.put(a);
        const t = a + b;
        a = b;
        b = t;
    }
}

var cleanups: u32 = 0;

fn guarded(y: *co.Yielder(u32)) !void {
    defer cleanups += 1;
    var i: u32 = 1;
    while (i <= 100) : (i += 1) { try y.put(i); }
}

const Point = struct { x: i32, y: i32 };

fn line(y: *co.Yielder(Point), n: i32) !void {
    var i: i32 = 0;
    while (i < n) : (i += 1) { try y.put(.{ .x = i, .y = i * 2 }); }
}

// 结构体参数：按值拷进生成器（造它的函数返回以后才开始跑）
const Span = struct { from: u32, step: u32, n: u32 };

fn walk(y: *co.Yielder(u32), s: Span) !void {
    var i: u32 = 0;
    while (i < s.n) : (i += 1) { try y.put(s.from + i * s.step); }
}

fn make_walk() co.Generator(u32) {
    return co.generator(u32, .{}, walk, .{Span{ .from = 3, .step = 2, .n = 4 }});
}

var started: u32 = 0;

fn lazy(y: *co.Yielder(u32)) !void {
    started += 1;
    try y.put(1);
}

fn total() u64 {
    var sum: u64 = 0;
    for x in co.generator(u32, .{}, count, .{10 as u32}) { sum += x; }
    return sum;
}

fn failing(y: *co.Yielder(u32)) !void {
    try y.put(1);
    try y.put(2);
    return error.bad;
}

pub fn main() void {
    var sum: u32 = 0;
    io.print("count");
    for x in co.generator(u32, .{}, count, .{5 as u32}) {
        io.print($" {x}");
        sum += x;
    }
    io.println($" sum {sum}");

    var g = co.generator(u32, .{}, down, .{3 as u32});
    io.print("manual");
    for _ in [0..5) {
        if (g.next()) |v| io.print($" {v}") else io.print(" null");
    }
    io.println("");
    g.deinit();

    io.print("fib");
    var n: u32 = 0;
    for x in co.generator(u64, .{}, fib, .{}) {
        io.print($" {x}");
        n += 1;
        if (n == 10) break;
    }
    io.println("");

    io.print("early");
    for x in co.generator(u32, .{}, guarded, .{}) {
        if (x > 2) break;
        io.print($" {x}");
    }
    io.println($" cleanup {cleanups}");

    io.print("points");
    for p in co.generator(Point, .{}, line, .{3 as i32}) { io.print($" ({p.x},{p.y})"); }
    var l = co.generator(u32, .{}, lazy, .{});
    io.println($" | lazy {started}");
    l.deinit();

    io.println($"total {total()}");

    var w = make_walk();
    io.print("walk");
    while (w.next()) |x| io.print($" {x}");
    io.println("");
    w.deinit();

    var f = co.generator(u32, .{}, failing, .{});
    io.print("failed");
    while (f.next()) |x| io.print($" {x}");
    const e = f.err() ?? error.none;
    io.println($" then error.{#error_name(e)}");
    f.deinit();
}
