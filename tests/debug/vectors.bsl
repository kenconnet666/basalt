// 调试器里的向量（tests/debug/debug.py）：分量、整个参加运算、比较；函数外面写的 lambda 里停得下来
import std.io;

const F3 = #Vector(3, f32);
const Op = struct { name: []const u8, run: *const fn (i32, i32) i32 };
const ops = [_]Op{.{ .name = "add", .run = |a, b| => {
    const sum = a + b;
    return sum;
} }};

fn move(p: F3, dt: f32) F3 {
    const v = F3{ 1, 2, 3 };
    const next = p + v * dt;
    return next;
}

const Wide = struct { name: []const u8, at: [3]i64 };

// 按地址传进来的参数：后面不再用到，照样看得到
fn spent(w: Wide, more: [6]i32) i64 {
    var sum = w.at[0] + more[5];
    for i in [0 as i64..40) { sum += i * sum % 7; }
    io.println($"{sum}");
    return sum;
}

pub fn main() void {
    _ = spent(.{ .name = "wide", .at = .{ 3, 4, 5 } }, .{ 1, 2, 3, 4, 5, 6 });
    var at = F3{ 0, 0, 0 };
    for i in [0..4) { at = move(at, i as f32); }
    io.println($"{ops[0].run(2, 5)} {at:.1}");
}
