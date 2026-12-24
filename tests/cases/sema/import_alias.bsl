// 导入列表里的别名：原来的名字在这个文件里没有；没用到的说别名（sema/import_alias_unused.bsl）
import ._modules.lib.{Point as P, twice as double};

pub fn main() void {
    const p = P{ .x = double(2) };
    _ = p;
    _ = twice(2); // #error(S001): unknown function 'twice': it's imported here under the name 'double' ('import ._modules.lib.{twice as double};')
}
