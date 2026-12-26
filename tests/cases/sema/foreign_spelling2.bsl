// Zig、Rust 的几处写法：各说这里怎么写，照着接着查
import std.io;

const Node = struct { next: ?*Node = null, n: u32 = 0 };

fn after(p: ?*Node) u32 {
    const a = p.?.n; // #error(P001): taking the value out of an optional is written '.!'
    const b = p.?; // #error(P001): taking the value out of an optional is written '.!'
    return a + b.n;
}

fn bump(n: *u32) void {
    n.* += 1;
}

pub fn main() void {
    var n: u32 = 1;
    bump(&mut n); // #error(P001): '&mut x' is written '&x' here: the pointer can write when 'x' is a 'var'
    const xs = [_]u32{ 1, 2 };
    for x in xs[0..].iter() { n += x; } // #error(S012): loop over it as it is: 'for x in xs { … }'
    io.println($"{after(null)} {n}");
}
