// 全局的表里 lambda 给 .{ .变体 = 值 }：那个联合只在类型函数造的 Fn(…) 里提到过，这时才解析它的变体（以前报 has no variant）
// #output: 2 1.50 none
import std.io;
import ._modules.columns.{Column};

const Order = struct { n: u32 };
const columns = [_]Column(Order){
    .{ .key = "half", .value = |o| => .{ .real = o.n as f64 / 2 } },
    .{ .key = "none", .value = |_| => .none },
};

pub fn main() void {
    const o = Order{ .n = 3 };
    io.print($"{columns.len}");
    for *x in &columns { switch (x.value.!(&o)) { .real => |v| io.print($" {v:.2}"), .none => io.print(" none"), .text => |s| io.print(s) } }
    io.println("");
}
