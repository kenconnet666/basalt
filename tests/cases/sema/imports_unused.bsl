// 没用到的 import 是警告（S102）：整个模块、选的名字；用到了的不报（普通文件里的 import x.* 第十五批删了，S115）
import std.core.io; // #error(S102): 'std.core.io' is imported but never used
import ._modules.lib.{Point, twice}; // #error(S102): 'twice' is imported but never used
import ._modules.lib as l;

pub fn main() void {
    const p = Point{ .x = l.limit };
    _ = p;
}
