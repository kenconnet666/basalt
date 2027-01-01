// 以前自举的检查器“还没移植”、现在报正经错误的写法
import std.io;

// 匿名类型不能在模块级条件表达式里静默变成大小为 0 的错误占位类型。
const BadLayout = if (#size_of(usize) == 4) struct { x: i32 } else struct { y: i64 }; // #error(S005): declare the type before using it

fn takes(p: *const u32) u32 {
    return p.*;
}

pub fn main() void {
    const a = u32(5); // #error(S011): convert with 'x as u32'
    const b = io(1); // #error(S011): isn't a function
    const c: u32 = &.{ 1, 2 }; // #error(S006): needs to know what it points at
    // 没有要的类型时照字面量自己的类型（元组）放成临时值、取地址：元素要有类型
    const t = &.{1}; // #error(S006): give the tuple element a type: write '1 as i32'
    _ = t;
    _ = struct { x: u32 }; // #error(S005): a type written in a function is declared
    _ = a;
    _ = b;
    _ = c;
    _ = takes(&(5 + 1)); // #error(S016): can't take the address
}

// x.f(…) 里的 f 第一个参数不是 x 的类型：以前悄悄放过去，编出来的是坏的 IR
const NotMethod = struct {
    n: u32 = 0,

    fn small(k: Holder2) bool {
        return k.n < 3;
    }

    fn check(self: NotMethod, k: Holder2) bool {
        return self.n == 0 and self.small(k); // #error(S012): 'NotMethod.small' has no self parameter
    }
};
const Holder2 = struct { n: u32 = 0 };
