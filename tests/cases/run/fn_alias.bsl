// 函数的别名（syntax.md 第 4 节，同 Zig）：const 的值是一个函数时，这个名字就是那个函数——本模块的、别的模块的（私有的也能经它转出）、
// 类型构造器实例里的（Math(f32).dot）、泛型的（照样按实参展开）；要函数指针的变量写类型
// #output: local 15 module 21 method 14 6 generic 7 2.5 pointer 15
import std.core.io;
import ._modules.geo;

fn triple(x: i32) i32 {
    return x * 3;
}

const thrice = triple;

const Math(T: type) = struct {
    pub const V = #Vector(3, T);

    pub fn dot(a: V, b: V) T {
        return #reduce_add(a * b);
    }
};

const dot = Math(f32).dot;
const dot64 = Math(f64).dot;

fn identity(x: $T) T {
    return x;
}

const same = identity;

pub fn main() void {
    const v = Math(f32).V{ 1, 2, 3 };
    const p: *fn (i32) i32 = triple; // 写了类型：函数指针的常量
    io.println($"local {thrice(5)} module {geo.seven_times(3)} method {dot(v, v)} {dot64(.{ 1, 1, 1 }, .{ 2, 2, 2 })} generic {same(7 as u8)} {same(2.5 as f64)} pointer {p(5)}");
}
