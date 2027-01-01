// 弃用的泛型函数、泛型方法、类型里的常量、写字面量时给的字段：用到的地方警告（2027-01-01 以前这几样不说）
import std.io;
import ._modules.old_members as lib;

pub fn main() void {
    const x = lib.Box{ .a = 1 }; // #error(S105): 'a' is deprecated: use b
    const y = lib.Box{ .b = lib.Box.max }; // #error(S105): 'max' is deprecated: use LIMIT
    const z = lib.generic(3 as i32); // #error(S105): 'generic' is deprecated: use plain
    const w = x.with(4 as i32); // #error(S105): 'with' is deprecated: use of
    io.println($"{y.b} {z} {w}");
}
