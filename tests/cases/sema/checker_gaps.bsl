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
    const c = &.{ 1, 2 }; // #error(S006): needs to know what it points at
    _ = struct { x: u32 }; // #error(S005): a type written in a function is declared
    _ = a;
    _ = b;
    _ = c;
    _ = takes(&5); // #error(S016): can't take the address
}
