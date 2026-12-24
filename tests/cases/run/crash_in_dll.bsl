// 在系统库里崩：没有调试信息的帧报出“模块!最近的导出函数”（std/diag/sym 的 os_describe），不是一个 ?
// #only: windows（Linux 的动态库由符号表给名字；macOS 问 dyld，名字不一样）
// #exit: 102
// #output: crash: access violation reading address
// #output: #0 ntdll.dll!
// #output: crash_in_dll.main  tests/cases/run/crash_in_dll.bsl:13
import std.io;

extern fn RtlMoveMemory(dst: usize, src: usize, n: usize) void;

pub fn main() void {
    io.println("copying");
    RtlMoveMemory(16, 32, 100);
    io.println("not reached");
}
