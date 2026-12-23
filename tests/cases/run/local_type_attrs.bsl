// 函数里声明的类型上也能写属性：@derive 生成比较、哈希、打印，@flags 是位标志（以前悄悄不算）
// #output: true true 1.5/2 same-hash true
// #output: 3 true
import std.io;

fn show(T: type, v: T) void {
    @derive(.eq, .order, .hash, .format)
    const Pair = struct { v: T, n: i32 };
    const a = Pair{ .v = v, .n = 2 };
    const b = Pair{ .v = v, .n = 3 };
    io.println($"{a == Pair{ .v = v, .n = 2 }} {a < b} {a.v}/{a.n} same-hash {#hash(a) == #hash(Pair{ .v = v, .n = 2 })}");
}

pub fn main() void {
    show(f64, 1.5);
    @flags
    const Mode = enum(u8) { read, write };
    const m: Mode = .read | .write;
    io.println($"{m as u8} {m.has_all(.write)}");
}
