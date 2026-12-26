// 指向向量的指针直接取分量、写分量（同结构体的字段）；夹在算式里的 if 后面 as：两支照自己的类型算，不被要求是目标类型
// #output: 5 2 7
// #output: 9 2 7
// #output: 4 6
// #output: 128 13
// #output: 200 -3
// #output: 7
import std.io;

const F3 = #Vector(3, f32);

fn lift(p: *F3, by: f32) void {
    p.x += by;
}

fn total(xs: []const F3) F3 {
    var out = F3{ 0, 0, 0 };
    for *x in xs { out = out + F3{ x.x, x.y, 0 }; }
    return out;
}

pub fn main() void {
    var v = F3{ 5, 2, 7 };
    const p = &v;
    io.println($"{p.x} {p.y} {p.z}");
    lift(p, 4);
    io.println($"{v.x} {v.y} {v.z}");
    const t = total(&.{ F3{ 1, 2, 3 }, F3{ 3, 4, 5 } });
    io.println($"{t.x} {t.y}");
    var l: f32 = 0.5;
    l += 0;
    const a = ((if (l > 0.2) l else l * 2) * 255 + 0.5) as u8;
    const b = (1.0 + (if (l > 0.2) l * 24 else l)) as i32;
    io.println($"{a} {b}");
    var n: i32 = -3;
    n += 0;
    io.println($"{(200 + (if (n < 0) 0 else n)) as u8} {((if (n < 0) n else 0) * 1) as i64}");
    const both = ((if (n < 0) 3 else 4) * 2 + 1) as f32; // 两支都是字面量的：照目标类型
    io.println($"{both}");
}
