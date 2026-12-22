// 访问坏地址的崩溃也展开内联层：出错的那一行、谁调的它（std/diag/runtime/crash.bsl）
// #release
// #not: wasm32（wasm 上没有调用栈、栈的保护页）
// #not: loongarch64（qemu-user 里经信号帧展开不了）
// #exit: 102
// #output: crash:
// #output: release_crash.read_at  tests/cases/run/release_crash.bsl:13
// #output: release_crash.load  tests/cases/run/release_crash.bsl:17
// #output: release_crash.main  tests/cases/run/release_crash.bsl:22
import std.io;

fn read_at(p: *const i32) i32 {
    return p.* + 1;
}

fn load(at: usize) i32 {
    return read_at(#ptr_from_int(*const i32, at));
}

pub fn main() void {
    const at: usize = #black_box(16 as usize); // 空指针那一页里的地址
    io.println($"{load(at)}");
}
