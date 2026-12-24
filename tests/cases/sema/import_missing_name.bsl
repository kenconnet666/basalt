// 不认识的名字正好是这个文件已经点名 import 的模块导出的：说并进那条 import（带改法）；起了别名的见 sema/import_alias.bsl。
// 还没 import 的模块导出的：报错后面挂一条备注指到那个声明。不是 pub 的不说
import ._modules.lib.{Point};

pub fn main() void {
    const p = Point{ .x = twice(2) }; // #error(S001): unknown function 'twice': the module '._modules.lib' exports it, add it to the names imported from there ('import ._modules.lib.{…, twice};')
    const m: Mark = .{}; // #error(S001): unknown type 'Mark': the module '._modules.lib' exports it, add it to the names imported from there
    _ = p;
    _ = m;
    _ = limit; // #error(S001): unknown name 'limit': the module '._modules.lib' exports it, add it to the names imported from there
    _ = secret(); // #error(S001): unknown function 'secret'
}
