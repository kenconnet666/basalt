//! long double 的数学函数（sinl、powl……）按 i386 的 System V 调用约定接到 x87_core.x86.bsl 的本体：long double 的参数在栈上（各占 12 字节，
//! 第一个在 4(%esp)），结果在 st(0)。x86_64 的在 x87.linux-x86_64.bsl。

@naked
export fn sinl() void {
    #asm(
        \\fldt 4(%esp)
        \\jmp bs_x87_sin
    );
}

@naked
export fn cosl() void {
    #asm(
        \\fldt 4(%esp)
        \\jmp bs_x87_cos
    );
}

@naked
export fn tanl() void {
    #asm(
        \\fldt 4(%esp)
        \\jmp bs_x87_tan
    );
}

@naked
export fn asinl() void {
    #asm(
        \\fldt 4(%esp)
        \\jmp bs_x87_asin
    );
}

@naked
export fn acosl() void {
    #asm(
        \\fldt 4(%esp)
        \\jmp bs_x87_acos
    );
}

@naked
export fn atanl() void {
    #asm(
        \\fldt 4(%esp)
        \\jmp bs_x87_atan
    );
}

@naked
export fn expl() void {
    #asm(
        \\fldt 4(%esp)
        \\jmp bs_x87_exp
    );
}

@naked
export fn exp2l() void {
    #asm(
        \\fldt 4(%esp)
        \\jmp bs_x87_exp2
    );
}

@naked
export fn logl() void {
    #asm(
        \\fldt 4(%esp)
        \\jmp bs_x87_log
    );
}

@naked
export fn log2l() void {
    #asm(
        \\fldt 4(%esp)
        \\jmp bs_x87_log2
    );
}

@naked
export fn log10l() void {
    #asm(
        \\fldt 4(%esp)
        \\jmp bs_x87_log10
    );
}

@naked
export fn floorl() void {
    #asm(
        \\fldt 4(%esp)
        \\jmp bs_x87_floor
    );
}

@naked
export fn ceill() void {
    #asm(
        \\fldt 4(%esp)
        \\jmp bs_x87_ceil
    );
}

@naked
export fn truncl() void {
    #asm(
        \\fldt 4(%esp)
        \\jmp bs_x87_trunc
    );
}

@naked
export fn roundl() void {
    #asm(
        \\fldt 4(%esp)
        \\jmp bs_x87_round
    );
}

// y, x：本体要 st(0) = x、st(1) = y
@naked
export fn atan2l() void {
    #asm(
        \\fldt 4(%esp)
        \\fldt 16(%esp)
        \\jmp bs_x87_atan2
    );
}

// x, y：本体要 st(0) = x、st(1) = y
@naked
export fn powl() void {
    #asm(
        \\fldt 16(%esp)
        \\fldt 4(%esp)
        \\jmp bs_x87_pow
    );
}

// a·b + c：x87 没有融合乘加，按整数精确算（quad.bsl 的 bs_fma80(结果, a, b, c)：按地址传 f80 的位模式）。
// 栈上留 44 字节（进来时 esp 是 16 的倍数减 4，减 44 以后对齐）：[0, 16) 四个参数，[16, 32) 结果；a、b、c 在原来的 4 / 16 / 28(%esp)
@naked
export fn fmal() void {
    #asm(
        \\subl $44, %esp
        \\leal 16(%esp), %eax
        \\movl %eax, (%esp)
        \\leal 48(%esp), %eax
        \\movl %eax, 4(%esp)
        \\leal 60(%esp), %eax
        \\movl %eax, 8(%esp)
        \\leal 72(%esp), %eax
        \\movl %eax, 12(%esp)
        \\calll bs_fma80
        \\fldt 16(%esp)
        \\addl $44, %esp
        \\retl
    );
}
