// 包里的 import 的编译期检查（build.md 第 1 节）：出不了包、找不到、不是 pub、auto import 写错地方、兄弟文件撞名、
// 从声明里再选名字、普通文件里的 import x.*（删了，S115）
import ...outside; // #error(P001): goes up one folder at most
import ..outside; // #error(S004): goes outside the package
import .missing; // #error(S004): can't find module 'missing'
import .bare; // #error(S004): the folder 'bare' has no index.bsl, so it has no names of its own; import its modules one by one: 'import .bare.one;'
import .lib.{hidden}; // #error(S017): 'hidden' is not pub
import .lib.{shown};
import .lib.shown.{x}; // #error(S004): 'shown' is a declaration
import .lib.{only_here}; // #error(S012): module 'errs.lib' has no 'only_here': it's in 'errs.beside', the file next to it: 'import errs.beside.{only_here};'
import .inner.*; // #error(S115): 'import x.*' was removed outside a folder's index.bsl
import .inner;
auto import std.io; // #error(S023): 'auto import' goes in a folder's index.bsl

pub fn main() void {
    _ = dup; // #error(S003): 'dup' is ambiguous
    _ = shown + inner.deep();
    _ = only_lib(); // #error(S001): unknown function 'only_lib': 'lib.bsl' has one, for itself only; mark it 'pub' there to use it here
    _ = inner.nope(); // #error(S012): module 'inner' has no 'nope'
}
