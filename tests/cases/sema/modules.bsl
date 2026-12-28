// import 同文件夹的模块：找不到、不是 pub、没有这个名字、模块不是值
import ._modules.lib;
import .nothing_here; // #error(S004): can't find module 'nothing_here'
import ..up; // #error(S004): can't find module 'up'
import std.core.no_such; // #error(S012): module 'std.core' has no 'no_such'

fn f() lib.Point {
    var p = lib.Point{ .x = 1 };
    p.move(1);
    p.reset(); // #error(S017): 'Point.reset' is not pub
    _ = lib.secret(); // #error(S017): 'secret' is not pub in module 'lib'
    _ = lib.missing; // #error(S012): module 'lib' has no 'missing'
    _ = lib; // #error(S002): 'lib' is a module, not a value
    _ = lib.Point(1); // #error(S011): 'lib.Point' is a type
    _ = lib.limit + lib.twice(2);
    const q: lib.limit = 1; // #error(S018): 'limit' is not a type
    _ = q;
    return p;
}

// 模块没读进来时调它：只报 import 那一处，实参里的参数不连带报“没用过”（S103）
fn through_missing(a: u32, b: u32) u32 {
    return nothing_here.f(a, b);
}

fn through_missing_member(a: u32, b: u32) u32 {
    return no_such.g(a, b);
}

pub fn main() void {
    _ = f();
    _ = through_missing(1, 2) + through_missing_member(3, 4);
}
