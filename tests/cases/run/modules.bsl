// 同一个文件夹（含子文件夹）里的模块（build.md 第 1 节）：import .x; 以后写 x.名字，pub 的才看得见；
// 模块之间互相 import；别的模块的类型、方法、全局变量；一个模块一个目标文件，panic 的位置和栈落在模块自己的 .bsl 里
// #output: dot = 11
// #output: area = 12
// #output: count = 2
// #output: unit = 1
// #release
import std.core.io;
import ._modules.geo;
import ._modules.shapes;

pub fn main() void {
    const a = geo.Vec2{ .x = 1, .y = 2 };
    const b = geo.Vec2{ .x = 3, .y = 4 };
    io.println($"dot = {geo.dot(a, b)}");
    const r = shapes.Rect{ .min = a, .max = geo.Vec2{ .x = 5, .y = 5 } };
    io.println($"area = {r.area()}");
    io.println($"count = {geo.counter}");
    io.println($"unit = {geo.unit_area()}");
}
