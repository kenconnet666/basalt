// 当值的 switch、if、?? 的一支里 &.{ … } 的临时活到外面那层块结束。
// release 档标了栈槽的生存期，以前 switch 的一支完了就让出栈位、读到别的东西（2026-12-31）
// #release
// #output: 4770 4770 4770 4779 4770 4770
// #output: 3450925845 472294928 11 40
import std.io;

const At = enum { head, body, foot };
var seed: u32 = 1;
fn next() u32 { seed = seed *% 7 +% 3; return seed; }
fn sum(xs: []const []const u32) u32 { var n: u32 = 0; for x in xs { for y in x { n += y; } } return n; }
const aa = [_]u32{ 1, 2 };
const bb = [_]u32{ 3 };

fn churn(n: u32) u32 { var xs: [32]u32 = undefined; for *x, i in xs, [0..) { x.* = n + i as u32; } var t: u32 = 0; for x in xs { t +%= x *% 3; } return t; }

fn by_switch(at: At, last: bool) u32 {
    const look: []const []const u32 = switch (at) {
        .head => &.{ &aa, &bb },
        .body => &.{ &aa, &bb, if (last) &aa else &.{} },
        .foot => &.{ &bb, if (last) &bb else &aa },
    };
    var t: u32 = 0;
    for i in [0 as u32..3) {
        const other: []const u32 = switch (at) { .head => &.{ next(), 1 }, else => &.{ next(), next(), next(), i } };
        t +%= churn(i) +% other[0] - other[0];
        t +%= sum(look);
    }
    return t;
}
fn by_if(last: bool) u32 {
    const look: []const u32 = if (last) &.{ next(), 2 } else &.{ 5, next(), 7 };
    const more: []const u32 = if (last) &.{ next(), next(), next(), next() } else &.{ next() };
    return look[0] +% look[1] +% more[0];
}
fn by_or(xs: ?[]const u32) u32 {
    const look = xs ?? &.{ next(), 2 };
    const more = xs ?? &.{ next(), next(), 9 };
    return look[1] +% more[2];
}
fn by_block(k: u32) u32 {
    var look: []const u32 = &.{};
    if (k > 1) look = &.{ next(), 40 };
    const more: []const u32 = &.{ next(), next() };
    _ = more;
    return if (look.len == 0) 0 else look[1];
}

pub fn main() void {
    for at in [_]At{ .head, .body, .foot } { io.print($"{by_switch(at, false)} {by_switch(at, true)} "); }
    io.println("");
    io.println($"{by_if(true)} {by_if(false)} {by_or(null)} {by_block(2)}");
}
