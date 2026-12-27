// 常量数据里有联合的按字节拼成紧凑的结构体：三个分量的向量写 12 字节、占 16，以前按 12 往后数，数组从第二项起全错位（2026-12-26）
// #release
// #output: a 1 0.5 crate 3 #888888
// #output: bb 4 6 rock 7
// #output: c 0 0 crate 9 #fff
import std.io;

const V3 = #Vector(3, f32);
const Crate = struct { size: V3 = .{ 1, 2, 3 }, color: []const u8 = "#888888" };
const Thing = union(enum) { crate: Crate, rock: u32 };
const Placed = struct { name: []const u8, what: Thing, at: V3 = .{ 0, 0, 0 } };

pub fn main() void {
    const all: []const Placed = &.{
        .{ .name = "a", .what = .{ .crate = .{} }, .at = .{ 1, 0, 0.5 } }, .{ .name = "bb", .what = .{ .rock = 7 }, .at = .{ 4, 5, 6 } },
        .{ .name = "c", .what = .{ .crate = .{ .size = .{ 7, 8, 9 }, .color = "#fff" } } }
    };
    for *p in all {
        io.print($"{p.name} {p.at.x} {p.at.z} ");
        switch (p.what) {
            .crate => |c| io.println($"crate {c.size.z} {c.color}"),
            .rock => |n| io.println($"rock {n}")
        }
    }
}
