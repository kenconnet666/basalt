// import 的名字写差了一点：包（std.cor）、别的包转出的模块（std.mem 在 std.core 里）、index.bsl 转出的模块（collection）、
// 文件夹里的文件（lst 对 list.bsl）都说最像的那个；一点不像的不乱猜
import std.cor.mem; // #error(S004): unknown standard package 'std.cor': not a package of the toolchain's std; did you mean 'std.core'?
import std.fs; // #error(S004): unknown standard package 'std.fs': 'fs' is a module of the package std.io, import 'std.io.fs'
import std.nothing_like_it; // #error(S004): unknown standard package 'std.nothing_like_it': not a package of the toolchain's std
import std.core.collection.list; // #error(S004): 'std.core' doesn't export a module 'collection' (other packages only see what its index.bsl exports); did you mean 'collections'?
import std.core.collections.lst; // #error(S012): module 'std.core.collections' has no 'lst'; did you mean 'list'? what the file 'list.bsl' has for others is given out by the folder

pub fn main() void {}
