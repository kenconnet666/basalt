// #Int(.unsigned, n) / #Int(.signed, n)：按位宽造整数类型（syntax.md 第 16 节）；泛型里要两倍宽的中间值、局部的类型别名
// #stage0: skip C++ 版的第 0 级没有 #Int
// #output: 340282366920938463426481119284349108225 128 16777214 24 true -64
import std.core.io;

// 平方不溢出：结果的类型按实参的宽度算（签名里也行）
fn square(x: $T) #Int(.unsigned, 2 * #bits(T)) {
    const W = #Int(.unsigned, 2 * #bits(T)); // 局部的类型别名
    return (x as W) * (x as W);
}

const U24 = #Int(.unsigned, 24);

pub fn main() void {
    const a: u64 = 0xffff_ffff_ffff_ffff;
    const sq = square(a);
    const s: U24 = 0xfffffe;
    const n: #Int(.signed, 7) = -64;
    io.println($"{sq} {#bits(#TypeOf(sq))} {s} {#bits(U24)} {#is_signed(#TypeOf(n))} {n}");
}
