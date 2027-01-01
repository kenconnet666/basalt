// 类型的别名写在前面、它指着的结构体又经指针指回别名（2026-12-31：C 头文件翻出来的到处是这样的圈，
// typedef struct _X X; typedef const X *PCX; struct _X { PCX *rows; }）：原来看谁先写，别名在前就报“依赖自己”
// #output: 1 2 7
import std.io;

pub const Alias = Middle;
pub const Middle = Node;
pub const Ptr = ?*const Alias;
pub const Node = struct { n: u32, rows: ?*Ptr = null, peer: ?*Alias = null };

pub const Shape = Kind; // 联合也一样
pub const Kind = union(enum) { leaf: u32, both: [2]*const Shape };

fn total(s: *const Shape) u32 {
    return switch (s.*) { .leaf => |n| n, .both => |*xs| total(xs[0]) + total(xs[1]) };
}

pub fn main() void {
    var a = Node{ .n = 1 };
    const b = Alias{ .n = 2, .peer = &a };
    const x = Shape{ .leaf = 3 };
    const y = Kind{ .leaf = 4 };
    io.println($"{b.peer.!.n} {b.n} {total(&.{ .both = .{ &x, &y } })}");
}
