//! Windows 上不链 C 运行时（toolchain.md 第 3 节的 ④）时生成的代码、LLVM 和系统要的那几样：进程入口、TLS 目录、
//! memcpy 这几个、栈探测、__main。只在这样的构建里读进来（load.Program.nocrt；消毒器、覆盖率、PGO、模糊测试、--profile、
//! 热重载、带 C / C++ 源码的包照旧链 C 运行时）。宿主运行时的模块（带 no-builtins：循环不会又换成调 memcpy 这些）。
//! 和 Linux 共用的（atexit、strlen……）在 libc.bsl，__cpu_model 在 cpu_model.bsl，数学函数在 libm/，memcpy 这几个在 memory.<目标>.bsl；
//! 和架构有关的（启动时的处理、TLS 目录、栈探测）在 arch.windows-<架构>.bsl（x86_64、aarch64）。

import ..libc.common as libc; // 单独读进来的运行时模块：名字要显式导入
import ..cpu.cpu_model;
import .arch;

extern fn main(argc: i32, argv: ?*anyopaque) i32; // 编译器生成的 C 的 main（调 bs_rt_init、程序的 main）
extern fn ExitProcess(code: u32) noreturn;
extern fn TerminateProcess(process: *anyopaque, code: u32) i32;
extern fn GetCurrentProcess() *anyopaque;

// 进程入口（lld 的 MinGW 模式默认找 mainCRTStartup）。std.sys.startup 自己读宽字符的命令行（GetCommandLineW），argc / argv 不用。
export fn mainCRTStartup() noreturn {
    arch.startup(); // 引用 TLS 目录（不然会被当成没人用的删掉）、x87 的精度
    cpu_model.detect_cpu();
    exit(main(0, null));
}

// C 库的 abort（diag.fuzz 这些调的）：同 MSVC 的退出码 3
export fn abort() noreturn {
    _ = TerminateProcess(GetCurrentProcess(), 3);
    unreachable;
}

// C 库的 exit（main 返回、std.io.process.exit）：倒着跑 atexit 登记的，再结束进程（没有 C 运行时就没有要刷的 FILE）。
// panic、崩溃不经这里（std.diag.runtime 的 bs_exit_now：不跑 atexit）
export fn exit(code: i32) noreturn {
    libc.run_atexit();
    ExitProcess(#bit_cast(u32, code));
}

// 生成的 main（函数名是 main）开头调它：MinGW 的约定是跑 .ctors 里的构造函数。basalt 的程序没有（要构造函数的
// 消毒器、覆盖率这些构建照旧链 C 运行时）
export fn __main() void {}
