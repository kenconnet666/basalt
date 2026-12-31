//*
Windows 上不链 C 运行时时和架构有关的（ARM64）：同 arch.windows-x86_64.bsl 的那几样。
*//

// 进程入口一开始：引用一下 TLS 目录（同 x86_64）
pub fn startup() void {
    _ = #asm(
        \\adrp {0}, _tls_used
        \\add {0}, {0}, :lo12:_tls_used
        , .{ .out = .{ "=r", usize } });
}

// ---------------------------------------------------------------- TLS（同 MinGW 的 tlssup.c；说明见 arch.windows-x86_64.bsl）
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
        \\.word 0
        \\.popsection
        \\.pushsection .rdata$T,"dr"
        \\.globl _tls_used
        \\.p2align 3
        \\_tls_used:
        \\.xword _tls_start
        \\.xword _tls_end
        \\.xword _tls_index
        \\.xword _tls_no_callbacks
        \\.word 0
        \\.word 0
        \\_tls_no_callbacks:
        \\.xword 0
        \\.popsection
        \\ret
    );
}

// 栈探测（同 compiler-rt 的 aarch64/chkstk.S）：x15 是这一帧要的字节数除以 16，一页一页往下碰；只改 x16、x17
@naked
export fn __chkstk() void {
    #asm(
        \\lsl x16, x15, #4
        \\mov x17, sp
        \\1:
        \\sub x17, x17, #4096
        \\subs x16, x16, #4096
        \\ldr xzr, [x17]
        \\b.gt 1b
        \\ret
    );
}
