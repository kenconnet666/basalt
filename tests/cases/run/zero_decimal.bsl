// #zero 收小数类型（单个的、结构体里的、数组里的）：是写成 0 的那个，印出来就是 0
// #output: 0 0 true [0, 0]
import std.io;

const Bill = struct { sum: d64, tax: d128, paid: bool, parts: [2]d64 };

pub fn main() void {
    const one = #zero(d64);
    const b = #zero(Bill);
    io.println($"{one} {b.sum} {b.tax == 0 and !b.paid} {b.parts:?}");
}
