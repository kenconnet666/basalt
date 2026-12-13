// 以前自举的检查器“还没移植”、现在报正经错误的写法
import std.core.io;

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
