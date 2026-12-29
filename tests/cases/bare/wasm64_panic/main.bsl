// 裸的 wasm64 上的 panic：消息和位置经宿主打到标准错误，退出码同宿主上的 101
// #targets: wasm64-none, wasm32-none
// #exit: 101
// #output: before
// #output: panic: index 7 is out of bounds for length 4
// #output: main.bsl:13
import std.wasm;

pub fn main() void {
    const xs = [_]u32{ 1, 2, 3, 4 };
    const i: usize = #black_box(7 as usize);
    wasm.print("before\n");
    wasm.print(if (xs[i] == 0) "zero\n" else "nonzero\n");
}
