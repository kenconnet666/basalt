// 函数类型里参数带名字（只给人看）；comptime 参数收没写类型的 lambda，结果类型从体推；#round_even、#copy_sign；mem.move、mem.set_int_at
// #output: 2 2 8 true
// #output: false 4 0.5
// #output: 2 4 -0 1 -3 -2
// #output: [0, 2, 2, -2] [-0.5, -1.5, -2.5, 2.5] 4
// #output: [1, 2, 1, 2, 3, 4] [1, 2, 3, 4, 1, 2]
import std.io;
import std.core.mem;

const Seen = Fn(line: u32, text: []const u8) bool;
const Hook = struct { ctx: ?*anyopaque = null, call: *fn (ctx: ?*anyopaque, n: i32) i32, last: Fn(i32, end: bool) bool };

fn each(text: []const u8, seen: Seen) u32 {
    var n: u32 = 0;
    for line in text.split("\n") {
        n += 1;
        if (!seen(n, line)) break;
    }
    return n;
}

fn twice(_ctx: ?*anyopaque, n: i32) i32 { return n * 2; }

fn apply(T: type, v: T, comptime f: Fn(T) $R) R { return f(v); }
fn first(v: $T, comptime f: Fn(T) $R) R { return f(v); }

pub fn main() void {
    const same: Fn(u32, []const u8) bool = |_, _| => true; // 名字不算类型的一部分
    const h = Hook{ .call = twice, .last = |n, end| => n == 8 and end };
    const doubled = h.call(h.ctx, 4);
    io.println($"{each("a\nb\nc", |n, t| => n < 2 or t.len == 0)} {each("a\nb", same)} {doubled} {h.last(doubled, true)}");
    io.println($"{apply(u32, 3, |a| => a == 0)} {first(3 as u32, |a| => a + 1)} {apply(i32, 1, |a| => a as f64 / 2)}");
    io.println($"{#round_even(2.5)} {#round_even(3.5)} {#round_even(-0.5)} {#round_even(1.2 as f32)} {#copy_sign(3.0, -0.0)} {#copy_sign(2 as f128, -1) as f64}");
    const v = #Vector(4, f32){ 0.5, 1.5, 2.5, -2.5 };
    io.println($"{#round_even(v)} {#copy_sign(v, -v)} {comptime #round_even(4.5)}");
    var xs = [_]u8{ 1, 2, 3, 4, 5, 6 };
    mem.move(xs[2..], xs[0..4]);
    io.print($"{xs:?} ");
    mem.move(xs[0..4], xs[2..]);
    mem.set_int_at(u16, &xs, 4, 0x0102, .big);
    io.println($"{xs:?}");
}
