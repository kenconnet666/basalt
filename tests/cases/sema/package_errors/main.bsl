// 包里的 import 的编译期检查（build.md 第 1 节）：出不了包、找不到、不是 pub、auto import 写错地方、兄弟文件撞名、
// 从声明里再选名字、.* 接在声明后面
import ...outside; // #error(P001): expected a name
import ..outside; // #error(S004): goes outside the package
import .missing; // #error(S004): can't find module 'missing'
import .lib.{hidden}; // #error(S017): 'hidden' is not pub
import .lib.{shown};
import .lib.shown.{x}; // #error(S004): 'shown' is a declaration
@allow(.style) // 用例查的就是 import x.*（普通文件里的写法第十五批弃用，删掉时一起改）
import .lib.shown.*; // #error(S004): 'shown' is a declaration
import .inner;
auto import std.core.io; // #error(S023): 'auto import' goes in a folder's index.bsl

pub fn main() void {
    _ = dup; // #error(S003): 'dup' is ambiguous
    _ = shown + inner.deep();
    _ = inner.nope(); // #error(S012): module 'inner' has no 'nope'
}
