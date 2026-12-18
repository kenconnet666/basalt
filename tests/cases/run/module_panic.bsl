// panic 发生在 import 进来的模块里：位置是那个模块的 .bsl，栈里是它的符号名（入口.路径.函数）
// #exit: 101
// #output: panic: index 3 is out of bounds for length 3
// #output: at tests/cases/run/_modules/geo.bsl:25
// #output: #0 module_panic._modules.geo.at
// #output: #1 module_panic.main
// #output: module_panic.bsl:13
import ._modules.geo;

pub fn main() void {
    const xs: [3]i32 = .{ 1, 2, 3 };
    var i: usize = 3;
    _ = geo.at(&xs, i);
    i = 0;
}
// #not: wasm32（wasm 上没有调用栈、栈的保护页；放在最后：上面的行号不变，输出里要对行号）
