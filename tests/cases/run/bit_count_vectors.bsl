// #ctz、#clz、#pop_count 收向量：逐个分量数，结果还是那样的向量；0 的分量是位宽。编译期和运行时一样（2027-01-02：以前只收一个整数）
// #output: .{ 0, 1, 8, 4 } .{ 8, 0, 0, 4 } .{ 8, 7, 0, 0 }
// #output: .{ 0, 1, 8, 4 } .{ 8, 0, 0, 4 } .{ 8, 7, 0, 0 }
// #output: 64 0 1 | 0 64 63 | 64 0 0
// #output: -1 has 32, 7 has 3
import std.io;

const V = #Vector(4, u8);

fn all(v: V) .{ V, V, V } { return .{ #pop_count(v), #ctz(v), #clz(v) }; }

fn show(t: .{ V, V, V }) void {
    for v, i in [_]V{ t.0, t.1, t.2 }, [0 as u32 ..) {
        const x = #bit_cast([4]u8, v);
        io.print($"{if (i == 0) "" else " "}.{{ {x[0]}, {x[1]}, {x[2]}, {x[3]} }}");
    }
    io.println("");
}

pub fn main() void {
    const in = V{ 0, 1, 255, 240 };
    show(comptime all(V{ 0, 1, 255, 240 }));
    show(all(#black_box(in)));
    const w = #black_box(#Vector(3, u64){ ~(0 as u64), 0, 1 });
    const p = #pop_count(w);
    const z = #clz(w);
    const t = #ctz(#Vector(3, u64){ w[1], w[0], w[2] });
    io.println($"{p[0]} {p[1]} {p[2]} | {z[0]} {z[1]} {z[2]} | {t[0]} {t[1]} {t[2]}");
    const s = #pop_count(#black_box(#Vector(2, i32){ -1, 7 })); // 有符号的照位模式数
    io.println($"-1 has {s[0]}, 7 has {s[1]}");
}
