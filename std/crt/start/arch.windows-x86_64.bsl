//! Windows 上不链 C 运行时时和架构有关的（x86_64）：启动时的处理、TLS 目录、栈探测。start.windows.bsl 调这里；ARM64 的在
//! arch.windows-aarch64.bsl，pub 的声明一样。

// 进程入口一开始：引用一下 TLS 目录（_tls_used：链接器按名字把它填进 PE 头，有引用才不会被当成没人用的删掉）；
// x87 按扩展精度算（f80）：Windows 起进程时精度控制是 53 位，MinGW 的 C 运行时启动时同样改成 64 位（fninit：控制字 0x037F）
pub fn startup() void {
    _ = #asm("leaq _tls_used(%rip), {0}", .{ .out = .{ "=r", usize } });
    #asm("fninit", .{ .clobber = .{"memory"} });
}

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
