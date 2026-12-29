// 函数指针（*fn）的变量能直接给要 Fn 的地方：上下文就是那个指针，不分配、也不指着谁的栈（syntax.md 第 13 节）
// #output: 11 20 11
// #output: 12 21 kept 7
// #output: 3 1 2
import std.io;

const Op = *fn (i32) i32;
const Holder = struct { f: Fn(i32) i32, g: ?Fn(i32) i32 = null };

fn inc(x: i32) i32 { return x + 1; }
fn twice(x: i32) i32 { return x * 2; }
fn pick(k: bool) Op { return if (k) inc else twice; }
fn apply(f: Fn(i32) i32, x: i32) i32 { return f(x); }

fn holder(f: Op) Holder { return .{ .f, .g = f }; } // 交出去也行：没有指着这里的栈

fn say(f: Fn([]const u8) void) void { f("kept"); }
fn show(s: []const u8) void { io.print($"{s} "); }

fn sorted(xs: []i32, before: *fn (i32, i32) bool) void {
    const less: Fn(i32, i32) bool = before;
    for i in [1..xs.len) {
        var k = i;
        while (k > 0 and less(xs[k], xs[k - 1])) : (k -= 1) { .{ xs[k], xs[k - 1] } = .{ xs[k - 1], xs[k] }; }
    }
}

pub fn main() void {
    const k = #black_box(true);
    const f = pick(k);
    const g = pick(!k);
    io.println($"{apply(f, 10)} {apply(g, 10)} {apply(inc, 10)}");
    const h = holder(f);
    io.print($"{h.f(11)} {h.g.!(20)} ");
    const s: *fn ([]const u8) void = show;
    say(s);
    const xs = [_]Op{ f, g };
    var sum: i32 = 0;
    for x in xs { sum += apply(x, 2); }
    io.println($"{sum}");
    var ys = [_]i32{ 1, 3, 2 };
    sorted(&ys, |a, b| => a % 3 < b % 3);
    io.println($"{ys[0]} {ys[1]} {ys[2]}");
}
