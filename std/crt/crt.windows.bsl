//! Windows 上不链 C 运行时（toolchain.md 第 3 节的 ④）时生成的代码、LLVM 和系统要的那几样：进程入口、TLS 目录、
//! memcpy 这几个、栈探测、__main。只在这样的构建里读进来（load.Program.nocrt；消毒器、覆盖率、PGO、模糊测试、--profile、
//! 热重载、带 C / C++ 源码的包照旧链 C 运行时）。宿主运行时的模块（带 no-builtins：循环不会又换成调 memcpy 这些）。
//! 和 Linux 共用的（atexit、strlen……）在 libc.bsl，__cpu_model 在 cpu_model.bsl，数学函数在 libm/。现在只有 x86_64（ARM64 的在 CI 上验证以后再加）。

import .libc; // 单独读进来的运行时模块：同一个文件夹的名字要显式导入
import .cpu_model;

extern fn main(argc: i32, argv: ?*anyopaque) i32; // 编译器生成的 C 的 main（调 bs_rt_init、程序的 main）
extern fn ExitProcess(code: u32) noreturn;
extern fn TerminateProcess(process: *anyopaque, code: u32) i32;
extern fn GetCurrentProcess() *anyopaque;

// 进程入口（lld 的 MinGW 模式默认找 mainCRTStartup）。std.sys.startup 自己读宽字符的命令行（GetCommandLineW），argc / argv 不用。
// 引用一下 TLS 目录（tls_directory 里的 _tls_used）：链接器按名字把它填进 PE 头，有引用才不会被当成没人用的删掉
export fn mainCRTStartup() noreturn {
    _ = #asm("leaq _tls_used(%rip), {0}", .{ .out = .{ "=r", usize } });
    // x87 按扩展精度算（f80）：Windows 起进程时精度控制是 53 位，MinGW 的 C 运行时启动时同样改成 64 位（fninit：控制字 0x037F）
    #asm("fninit", .{ .clobber = .{"memory"} });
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

// ---------------------------------------------------------------- TLS（同 MinGW 的 tlssup.c）
// 编译器把线程局部变量放进 .tls$ 节、按 _tls_index 和段内偏移访问；系统按 _tls_used 这个目录（IMAGE_TLS_DIRECTORY64）
// 给每个线程拷一份 [_tls_start, _tls_end)。开头、结尾的标记各一个字节（.tls 排在 .tls$ 前面、.tls$ZZZ 在后面）。
// 目录里是几个地址：basalt 的全局变量的初值还不能是别的变量的地址，用汇编写数据（这个函数本身不调；导出才会生成）
@naked
export fn bs_tls_directory() void {
    #asm(
        \\.pushsection .tls,"dw"
        \\_tls_start:
        \\.byte 0
        \\.popsection
        \\.pushsection .tls$ZZZ,"dw"
        \\_tls_end:
        \\.byte 0
        \\.popsection
        \\.pushsection .data$_tls_index,"dw"
        \\.globl _tls_index
        \\.p2align 2
        \\_tls_index:
        \\.long 0
        \\.popsection
        \\.pushsection .rdata$T,"dr"
        \\.globl _tls_used
        \\.p2align 3
        \\_tls_used:
        \\.quad _tls_start
        \\.quad _tls_end
        \\.quad _tls_index
        \\.quad _tls_no_callbacks
        \\.long 0
        \\.long 0
        \\_tls_no_callbacks:
        \\.quad 0
        \\.popsection
        \\retq
    );
}

// ---------------------------------------------------------------- memcpy 这几个（Win64：rcx、rdx、r8；rdi、rsi 是被调用方保存的）
// rep movsb / stosb：有 ERMS 的 CPU 上大块快，小块（几十字节）也过得去；LLVM 把定长的小拷贝自己展开，调到这里的多是变长的

@naked
export fn memcpy(dst: [*]u8, src: [*]const u8, n: usize) void { // C 的原型返回 dst：汇编把它放进 rax
    #asm(
        \\movq %rcx, %rax
        \\movq %rdi, %r9
        \\movq %rsi, %r10
        \\movq %rcx, %rdi
        \\movq %rdx, %rsi
        \\movq %r8, %rcx
        \\rep movsb
        \\movq %r9, %rdi
        \\movq %r10, %rsi
        \\retq
    );
}

// 重叠时：目标在源的后面就从后往前拷（方向标志拷完复位）
@naked
export fn memmove(dst: [*]u8, src: [*]const u8, n: usize) void { // 返回 dst（rax）
    #asm(
        \\movq %rcx, %rax
        \\movq %rdi, %r9
        \\movq %rsi, %r10
        \\movq %rcx, %rdi
        \\movq %rdx, %rsi
        \\movq %r8, %rcx
        \\cmpq %rsi, %rdi
        \\jbe 1f
        \\leaq (%rsi,%rcx), %r11
        \\cmpq %r11, %rdi
        \\jae 1f
        \\leaq -1(%rsi,%rcx), %rsi
        \\leaq -1(%rdi,%rcx), %rdi
        \\std
        \\rep movsb
        \\cld
        \\jmp 2f
        \\1:
        \\rep movsb
        \\2:
        \\movq %r9, %rdi
        \\movq %r10, %rsi
        \\retq
    );
}

@naked
export fn memset(dst: [*]u8, byte: i32, n: usize) void { // 返回 dst（rax）
    #asm(
        \\movq %rcx, %r9
        \\movq %rdi, %r10
        \\movq %rcx, %rdi
        \\movl %edx, %eax
        \\movq %r8, %rcx
        \\rep stosb
        \\movq %r10, %rdi
        \\movq %r9, %rax
        \\retq
    );
}

// 栈探测（MinGW 的 ___chkstk_ms，同 compiler-rt 的 chkstk.S）：rax 是这一帧要的字节数，一页一页往下碰（Windows 的栈按需提交，
// 跳过保护页会访问违例）；除了标志不动别的寄存器，rsp 不动（调用方自己减）
@naked
export fn ___chkstk_ms() void {
    #asm(
        \\pushq %rcx
        \\pushq %rax
        \\cmpq $0x1000, %rax
        \\leaq 24(%rsp), %rcx
        \\jb 1f
        \\2:
        \\subq $0x1000, %rcx
        \\orq $0, (%rcx)
        \\subq $0x1000, %rax
        \\cmpq $0x1000, %rax
        \\ja 2b
        \\1:
        \\subq %rax, %rcx
        \\orq $0, (%rcx)
        \\popq %rax
        \\popq %rcx
        \\retq
    );
}
