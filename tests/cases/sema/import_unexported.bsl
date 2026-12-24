// import 够不着的模块：文件夹里有这个文件、它的 index.bsl 没导出——说它在、别的包只看得见 index.bsl 导出的，
// 包最上面转出了的说从哪 import；写了 index 的说文件夹的 index.bsl 就是文件夹自己
import std.core.mem;
import std.core.collections; // #warning(S102): 'collections' is imported but never used
import std.core.collections.slice; // #error(S012): module 'std.core.collections' has no 'slice': the file 'slice.bsl' is there, but other packages only see what index.bsl exports; import 'std.core.slice'
import std.io.fs.index; // #error(S012): module 'std.io.fs' has no 'index': a folder's index.bsl is the folder itself, import 'std.io.fs'
import std.core.collections.nothing; // #error(S012): module 'std.core.collections' has no 'nothing'

pub fn first(xs: []const u8) mem.Allocator {
    _ = xs;
    return mem.c_allocator();
}
