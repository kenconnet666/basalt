// 可选的编译期检查（syntax.md 第 9 节）
const Point = struct { x: i32 };

fn f(p: ?Point, n: i32, maybe: ?u8) void {
    const a = null; // #error(S006): 'null' needs a type to land on
    _ = n orelse 0; // #error(S002): 'orelse' needs an optional on the left
    _ = p.x; // #error(S002): write '?.x'
    _ = n?.x; // #error(S002): '?.' needs an optional on the left
    if (n) |v| _ = v; // #error(S002): a capture '|x|' needs an optional here
    _ = n.!; // #error(S002): '.!' needs an error union or an optional
    if (n == null) {} // #error(S002): only an optional can be compared with 'null'
    if (maybe == maybe) {} // #error(S002): can't compare ?u8 with '=='
    if (maybe) |*m| m.* = 1; // #error(S009): can't assign through a constant
    const b: ?u8 = 300; // #error(S007): doesn't fit in u8
    const c: ?void = null; // #error(S002): an optional needs a value type
    _ = a;
    _ = b;
    _ = c;
    const x: u8 = maybe orelse 0;
    const y = p?.x orelse 0;
    _ = x;
    _ = y;
}

pub fn main() void {
    f(null, 1, 2);
}
