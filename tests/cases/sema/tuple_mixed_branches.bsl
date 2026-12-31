// .{ if (c) A{} else B{} }：元组字面量的一格里，几支是不同的结构体（或者有一支是文字）时这一格是 A | B；数字混着、不在元组里的照旧报
const A = struct { x: i32 };
const B = struct { s: []const u8 };

fn take(xs: $T) void { _ = xs; }

pub fn main() void {
    const c = #type_name(A).len > 3;
    var n: u32 = 0;
    if (c) n = 1;
    take(.{ if (n == 0) A{ .x = 1 } else B{ .s = "b" }, if (n == 0) A{ .x = 1 } else if (n == 1) "b" else null });
    take(.{ switch (n) { 0 => A{ .x = 1 }, 1 => B{ .s = "b" }, else => null } });
    take(.{ if (n == 0) 1 as u32 else 2.5 as f64 }); // #error(S002): the two sides have different types: u32 and f64
    take(.{ if (n == 0) A{ .x = 1 } else 5 as u32 }); // #error(S002): the two sides have different types: A and u32
    const u = if (n == 0) A{ .x = 1 } else B{ .s = "b" }; // #error(S002): the two sides have different types: A and B
    _ = u;
}
