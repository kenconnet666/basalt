// 向量字面量写在运算符左边的照右边认；math.tau、smoothstep、gcd、lcm；插值里两支都是数的 if（2026-12-27，写短片时撞到的）
// #output: 2 2 3
// #output: 0.5 2 0
// #output: 0.5 1 1.5
// #output: 25
// #output: true
// #output: 0.5 1 0.84375
// #output: 6 6 7 12 0
// #output: 8 0.5 3 -1 ok
import std.core.math;
import std.io;

const F3 = math.Vec3;

fn show(v: F3) void {
    io.println($"{v.x} {v.y} {v.z}");
}

const Money = struct {
    cents: i64,

    pub fn operator+(a: Money, b: Money) Money {
        return .{ .cents = a.cents + b.cents };
    }
};

pub fn main() void {
    const at = F3{ 1, 2, 3 };
    const x: f32 = 0.5;
    show(.{ 1, 0, 0 } + at);
    show(.{ x, 2 * x, 0 } * at);
    show(.{ 1, 2, 3 } * x); // 右边是个数：照参数要的向量认
    const m = .{ .cents = 5 } + Money{ .cents = 20 };
    io.println($"{m.cents}");
    const half: f32 = math.tau / 2;
    io.println($"{half == math.pi as f32}");
    io.println($"{math.smoothstep(0.0 as f64, 10.0, 5.0)} {math.smoothstep(0.0 as f64, 1.0, 7.0)} {math.smoothstep(1.0 as f64, 0.0, 0.25)}");
    io.println($"{math.gcd(12 as u32, 18)} {math.gcd(-12 as i32, 18)} {math.gcd(0 as i64, 7)} {math.lcm(4 as u32, 6)} {math.lcm(0 as i32, 6)}");
    const deep = x > 1;
    io.println($"{if (deep) 10 else 8} {if (deep) 1.5 else 0.5} {if (deep) 1 else if (m.cents > 90) 2 else 3} {if (deep) 1 else -1} {if (deep) "no" else "ok"}");
}
