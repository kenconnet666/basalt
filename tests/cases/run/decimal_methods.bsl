// 数的方法用在十进制上（syntax.md 第 8 节）；round_to：留几位小数，一半的远离 0
// #output: 2.345 -1 -2.35 -2 1300 1.2 9.5
// #output: -1.3 1200.0
import std.io;

pub fn main() void {
    const d: d128 = -2.345;
    const p: d64 = 1250;
    const q: d64 = 9.5;
    io.println($"{d.abs()} {d.sign()} {d.round_to(2)} {d.round_to(0)} {p.round_to(-2)} {(1.2 as d64).min(q)} {q.clamp(1, 20)}");
    const f: f64 = -1.25;
    io.println($"{f.round_to(1)} {(1234.0 as f64).round_to(-2):.1}");
}
