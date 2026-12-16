// 生成器（syntax.md 第 19.1 节）：async fn 返回 co.Gen(T)、体里 yield；调用不跑体，next() 跑到下一个 yield；
// 直接接 for（循环结束时放掉帧）；提前 break / deinit 挂起着的生成器跑它登记的 关闭回调；return; 结束；结构体也能 yield
// #output: count 0 1 2 3 4 sum 10
// #output: manual 3 2 1 null null
// #output: fib 0 1 1 2 3 5 8 13 21 34
// #output: early 1 2 cleanup 1
// #output: points (0,0) (1,2) (2,4) | lazy 0
// #output: total 45
// #output: walk 3 5 7 9
import std.io;
import std.core.co;

async fn count(n: u32) co.Gen(u32) {
    for i in [0..n) { yield i as u32; }
}

async fn down(from: u32) co.Gen(u32) {
    var i = from;
    while (i > 0) : (i -= 1) yield i;
}

async fn fib() co.Gen(u64) {
    var a: u64 = 0;
    var b: u64 = 1;
    while (true) {
        yield a;
        const t = a + b;
        a = b;
        b = t;
    }
}

var cleanups: u32 = 0;

async fn guarded() co.Gen(u32) {
    #coro_on_close(|| => { cleanups += 1; });
    var i: u32 = 1;
    while (true) : (i += 1) {
        if (i > 100) return;
        yield i;
    }
}

const Point = struct { x: i32, y: i32 };

async fn line(n: i32) co.Gen(Point) {
    var i: i32 = 0;
    while (i < n) : (i += 1) yield .{ .x = i, .y = i * 2 };
}

// 结构体参数：调用方给的是临时的地址，生成器要拷进自己的帧（调用结束以后才开始跑）
const Span = struct { from: u32, step: u32, n: u32 };

async fn walk(s: Span) co.Gen(u32) {
    var i: u32 = 0;
    while (i < s.n) : (i += 1) yield s.from + i * s.step;
}

fn make_walk() co.Gen(u32) {
    return walk(.{ .from = 3, .step = 2, .n = 4 });
}

var started: u32 = 0;

async fn lazy() co.Gen(u32) {
    started += 1;
    yield 1;
}

fn total() u64 {
    var sum: u64 = 0;
    for x in count(10) { sum += x; }
    return sum;
}

pub fn main() void {
    var sum: u32 = 0;
    io.print("count");
    for x in count(5) {
        io.print($" {x}");
        sum += x;
    }
    io.println($" sum {sum}");

    var g = down(3);
    io.print("manual");
    for _ in [0..5) {
        if (g.next()) |v| io.print($" {v}") else io.print(" null");
    }
    io.println("");

    io.print("fib");
    var n: u32 = 0;
    for x in fib() {
        io.print($" {x}");
        n += 1;
        if (n == 10) break;
    }
    io.println("");

    io.print("early");
    for x in guarded() {
        if (x > 2) break;
        io.print($" {x}");
    }
    io.println($" cleanup {cleanups}");

    io.print("points");
    for p in line(3) { io.print($" ({p.x},{p.y})"); }
    var l = lazy();
    io.println($" | lazy {started}");
    l.deinit();

    io.println($"total {total()}");

    var w = make_walk(); // 参数的临时变量在 make_walk 里，已经没了
    io.print("walk");
    while (w.next()) |x| io.print($" {x}");
    io.println("");
    w.deinit();
    g.deinit();
}
