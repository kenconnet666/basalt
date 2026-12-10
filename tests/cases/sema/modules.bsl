// import 同文件夹的模块：找不到、不是 pub、没有这个名字、模块不是值
import ._modules.lib;
import .nothing_here; // #error(S004): can't find module 'nothing_here'
import ..up; // #error(S004): can't find module 'up'

fn f() lib.Point {
    var p = lib.Point{ .x = 1 };
    p.move(1);
    p.reset(); // #error(S017): 'Point.reset' is not pub
    _ = lib.secret(); // #error(S017): 'secret' is not pub in module 'lib'
    _ = lib.missing; // #error(S012): module 'lib' has no 'missing'
    _ = lib; // #error(S002): 'lib' is a module, not a value
    _ = lib.Point(1); // #error(S011): 'Point' is a type
    _ = lib.limit + lib.twice(2);
    const q: lib.limit = 1; // #error(S018): 'limit' is not a type
    _ = q;
    return p;
}

pub fn main() void {
    _ = f();
}
