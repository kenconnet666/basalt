// 接 C 的库头一遍常写错的（2026-12-31 把 Lua 嵌进来时撞到的）
// #not: wasm32（wasm 上没有 C 的头文件）
import vm;

fn hello(s: *vm.state) i32 {
    return vm.type(s, 1); // #error(S012): module 'vm' has no 'type': it's 'type_' here, 'type' is a word of the language
}

pub fn start(s: *vm.state) void {
    vm.push(s, hello); // #error(S002): (null can come in as parameter 1: take '?*state', and write 'x.!' inside where it never is)
}
