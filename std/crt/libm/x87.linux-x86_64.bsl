//! long double 的数学函数（sinl、powl……）按 System V 的调用约定接到 x87_core.x86_64.bsl 的本体：long double 的参数在栈上（各占 16 字节，
//! 第一个在 8(%rsp)），结果在 st(0)。mingw 的在 x87.windows-x86_64.bsl。

@naked
export fn sinl() void {
    #asm(
        \\fldt 8(%rsp)
        \\jmp bs_x87_sin
    );
}

@naked
export fn cosl() void {
    #asm(
        \\fldt 8(%rsp)
        \\jmp bs_x87_cos
    );
}

@naked
export fn tanl() void {
    #asm(
        \\fldt 8(%rsp)
        \\jmp bs_x87_tan
    );
}

@naked
export fn asinl() void {
    #asm(
        \\fldt 8(%rsp)
        \\jmp bs_x87_asin
    );
}

@naked
export fn acosl() void {
    #asm(
        \\fldt 8(%rsp)
        \\jmp bs_x87_acos
    );
}

@naked
export fn atanl() void {
    #asm(
        \\fldt 8(%rsp)
        \\jmp bs_x87_atan
    );
}

@naked
export fn expl() void {
    #asm(
        \\fldt 8(%rsp)
        \\jmp bs_x87_exp
    );
}

@naked
export fn exp2l() void {
    #asm(
        \\fldt 8(%rsp)
        \\jmp bs_x87_exp2
    );
}

@naked
export fn logl() void {
    #asm(
        \\fldt 8(%rsp)
        \\jmp bs_x87_log
    );
}

@naked
export fn log2l() void {
    #asm(
        \\fldt 8(%rsp)
        \\jmp bs_x87_log2
    );
}

@naked
export fn log10l() void {
    #asm(
        \\fldt 8(%rsp)
        \\jmp bs_x87_log10
    );
}

@naked
export fn floorl() void {
    #asm(
        \\fldt 8(%rsp)
        \\jmp bs_x87_floor
    );
}

@naked
export fn ceill() void {
    #asm(
        \\fldt 8(%rsp)
        \\jmp bs_x87_ceil
    );
}

@naked
export fn truncl() void {
    #asm(
        \\fldt 8(%rsp)
        \\jmp bs_x87_trunc
    );
}

@naked
export fn roundl() void {
    #asm(
        \\fldt 8(%rsp)
        \\jmp bs_x87_round
    );
}

// y, x：本体要 st(0) = x、st(1) = y
@naked
export fn atan2l() void {
    #asm(
        \\fldt 8(%rsp)
        \\fldt 24(%rsp)
        \\jmp bs_x87_atan2
    );
}

// x, y：本体要 st(0) = x、st(1) = y
@naked
export fn powl() void {
    #asm(
        \\fldt 24(%rsp)
        \\fldt 8(%rsp)
        \\jmp bs_x87_pow
    );
}

// a·b + c：x87 没有融合乘加，按整数精确算（quad.bsl 的 bs_fma80：参数、结果按地址传 f80 的位模式）。
// 栈上留 16 字节放结果（进来时 rsp 是 16 的倍数减 8，减 24 以后对齐）：参数在原来的 8 / 24 / 40(%rsp)
@naked
export fn fmal() void {
    #asm(
        \\subq $24, %rsp
        \\movq %rsp, %rdi
        \\leaq 32(%rsp), %rsi
        \\leaq 48(%rsp), %rdx
        \\leaq 64(%rsp), %rcx
        \\callq bs_fma80
        \\fldt (%rsp)
        \\addq $24, %rsp
        \\retq
    );
}
