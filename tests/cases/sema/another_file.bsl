// 不认识的名字在整个 import 了的模块里：说经那个模块的名字写；专门登记过的说法（range、println）照旧排在前面
import std.io;
import ._modules.lib as things;

pub fn main() void {
    const p: Point = .{ .x = 1 }; // #error(S001): unknown type 'Point': it's in a module imported here, write 'things.Point'
    io.println($"{twice(2)} {p.x}"); // #error(S001): unknown function 'twice': it's in a module imported here, write 'things.twice'
    println("x"); // #error(S001): unknown function 'println': printing is 'io.println(…)' (import std.io)
}
