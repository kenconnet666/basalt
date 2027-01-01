// 值在左、可空的在右也能比相等：packed struct（按整个整数比）、元组（逐个比）；没有值的和什么都不相等
// #output: true false false true
// #output: true false false true
import std.io;

const Lit = packed struct(u32) { negative: bool, at: u31 };

fn say(x: Lit, now: ?Lit) void { io.print($"{x == now} "); }

pub fn main() void {
    const x = Lit{ .negative = true, .at = 7 };
    say(x, x);
    say(x, null);
    say(x, .{ .negative = false, .at = 7 });
    const none: ?Lit = null;
    io.println($"{x != none}");
    const p: .{ u8, i32 } = .{ 1, -2 };
    const same: ?.{ u8, i32 } = p;
    const other: ?.{ u8, i32 } = .{ 1, 2 };
    const no: ?.{ u8, i32 } = null;
    io.println($"{p == same} {p == other} {p == no} {p != no}");
}
