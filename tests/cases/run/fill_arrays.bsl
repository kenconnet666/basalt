// #splat / #zero 填数组：类型从要它的地方来；x 只算一次；全 0、同一个字节、整数、结构体、可选、嵌套的数组；当默认值、全局的初值、编译期
// #release
// #output: 1 7 7 7 calls 1
// #output: 0 0 255 255 4096
// #output: 1.5 1.5 abc abc abc
// #output: 3 null null 2 2
// #output: 9 9 true true
// #output: 8 8 60 1 1 1 1
import std.io;

var calls: u32 = 0;

fn next() u32 {
    calls += 1;
    return 7;
}

const Cell = struct { w: f32, name: []const u8 };

const Counts = struct {
    seen: [12]u32 = #zero,
    first: [12]?u32 = #splat(null),
    each: [12]u8 = #splat(2),
};

const table: [20]i64 = #splat(9);
const flags = #splat([10]bool, true);

fn sum(xs: [40]u32) u32 {
    var out: u32 = 0;
    for x in xs { out += x; }
    return out;
}

const total = comptime sum(#splat(1 as u32 + 0));

pub fn main() void {
    const xs: [16]u32 = #splat(next());
    io.println($"{calls} {xs[0]} {xs[7]} {xs[15]} calls {calls}");
    const zeros = #zero([4096]u8);
    const ones: [4096]u8 = #splat(0xff);
    var n: usize = 0;
    for x in ones { if (x == 255) n += 1; }
    io.println($"{zeros[0]} {zeros[4095]} {ones[0]} {ones[4095]} {n}");
    const cells = #splat([11]Cell, Cell{ .w = 1.5, .name = "abc" });
    io.println($"{cells[0].w} {cells[10].w} {cells[0].name} {cells[5].name} {cells[10].name}");
    var c = Counts{};
    c.seen[3] = 3;
    io.println($"{c.seen[3]} {c.first[0]:?} {c.first[11]:?} {c.each[0]} {c.each[11]}");
    io.println($"{table[0]} {table[19]} {flags[0]} {flags[9]}");
    const grid: [9][10]u16 = #splat(#splat(8));
    const v: #Vector(4, i32) = #splat(1);
    const few: [2]u8 = #splat(30);
    io.println($"{grid[0][0]} {grid[8][9]} {few[0] + few[1]} {v.x} {v.y} {v.z} {v.w}");
    if (total != 40) #panic("comptime");
}
