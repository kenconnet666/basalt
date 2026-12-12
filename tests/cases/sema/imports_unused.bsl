// 没用到的 import 是警告（S102）：整个模块、选的名字、.*；用到了的不报
import std.core.io; // #error(S102): 'std.core.io' is imported but never used
import ._modules.lib.{Point, twice}; // #error(S102): 'twice' is imported but never used
@allow(.style) // 用例查的就是 import x.*（普通文件里的写法第十五批弃用，删掉时一起改）
import ._modules.lib.*; // #error(S102): nothing from '._modules.lib.*' is used
import ._modules.lib as l;

pub fn main() void {
    const p = Point{ .x = l.limit };
    _ = p;
}
