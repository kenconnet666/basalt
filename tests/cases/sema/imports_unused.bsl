// 没用到的 import 是警告（S102）：整个模块、选的名字；用到了的不报（普通文件里的 import x.* 第十五批删了，S115）
import std.io; // #error(S102): 'std.io' is imported but never used
import ._modules.lib.{Point, twice}; // #error(S102): 'twice' is imported but never used
import ._modules.lib as l;
import ._modules.lib.{Mark}; // 只用在属性上，那个泛型函数又没人调：也算用到

pub fn main() void {
    const p = Point{ .x = l.limit };
    _ = p;
}

@Mark
pub fn unused_generic(x: $T) T {
    return x;
}
