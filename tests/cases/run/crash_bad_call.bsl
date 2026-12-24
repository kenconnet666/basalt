// 经函数指针跳到坏地址上：被跳过去的那一层没有帧，调用栈里还是要有“是谁跳的”（std/diag/runtime/crash.bsl）
// #not: loongarch64（qemu-user 里经信号帧展开不了）
// #exit: 102
// #output: crash: access violation
// #output: crash_bad_call.jump  tests/cases/run/crash_bad_call.bsl:11
// #output: crash_bad_call.main  tests/cases/run/crash_bad_call.bsl:16
import std.io;

fn jump(at: usize) i32 {
    const f = #ptr_from_int(*fn () i32, at);
    return f() + 1;
}

pub fn main() void {
    const at: usize = #black_box(16 as usize); // 空指针那一页里的地址
    io.println($"{jump(at)}");
}
// #not: wasm32（wasm 上没有调用栈；放在最后：上面的行号不变）
