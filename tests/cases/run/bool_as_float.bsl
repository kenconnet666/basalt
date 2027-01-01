// b as f64：0 或者 1，同 C 的 (double)b；编译期一样
// #output: 1 0 1 0.5
import std.io;

const on = true as f32;

pub fn main() void {
    const xs = [_]bool{ true, false };
    var n: f64 = 0;
    for x in xs { n += x as f64; }
    io.println($"{xs[0] as f64} {xs[1] as f32} {on} {n / xs.len as f64}");
}
