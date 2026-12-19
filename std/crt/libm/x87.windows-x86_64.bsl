//! long double 的数学函数按 mingw 的调用约定（Windows x64：long double 是 16 字节，参数按地址传，结果写进调用方给的地方——
//! 隐藏的第一个参数 rcx，rax 也返回它）接到 x87_core.x86_64.bsl 的本体。System V 的在 x87.linux-x86_64.bsl。

@naked
export fn sinl() void {
    #asm(
        \\fldt (%rdx)
        \\callq bs_x87_sin
        \\fstpt (%rcx)
        \\movq %rcx, %rax
        \\retq
    );
}

@naked
export fn cosl() void {
    #asm(
        \\fldt (%rdx)
        \\callq bs_x87_cos
        \\fstpt (%rcx)
        \\movq %rcx, %rax
        \\retq
    );
}

@naked
export fn tanl() void {
    #asm(
        \\fldt (%rdx)
        \\callq bs_x87_tan
        \\fstpt (%rcx)
        \\movq %rcx, %rax
        \\retq
    );
}

@naked
export fn asinl() void {
    #asm(
        \\fldt (%rdx)
        \\callq bs_x87_asin
        \\fstpt (%rcx)
        \\movq %rcx, %rax
        \\retq
    );
}

@naked
export fn acosl() void {
    #asm(
        \\fldt (%rdx)
        \\callq bs_x87_acos
        \\fstpt (%rcx)
        \\movq %rcx, %rax
        \\retq
    );
}

@naked
export fn atanl() void {
    #asm(
        \\fldt (%rdx)
        \\callq bs_x87_atan
        \\fstpt (%rcx)
        \\movq %rcx, %rax
        \\retq
    );
}

@naked
export fn expl() void {
    #asm(
        \\fldt (%rdx)
        \\callq bs_x87_exp
        \\fstpt (%rcx)
        \\movq %rcx, %rax
        \\retq
    );
}

@naked
export fn exp2l() void {
    #asm(
        \\fldt (%rdx)
        \\callq bs_x87_exp2
        \\fstpt (%rcx)
        \\movq %rcx, %rax
        \\retq
    );
}

@naked
export fn logl() void {
    #asm(
        \\fldt (%rdx)
        \\callq bs_x87_log
        \\fstpt (%rcx)
        \\movq %rcx, %rax
        \\retq
    );
}

@naked
export fn log2l() void {
    #asm(
        \\fldt (%rdx)
        \\callq bs_x87_log2
        \\fstpt (%rcx)
        \\movq %rcx, %rax
        \\retq
    );
}

@naked
export fn log10l() void {
    #asm(
        \\fldt (%rdx)
        \\callq bs_x87_log10
        \\fstpt (%rcx)
        \\movq %rcx, %rax
        \\retq
    );
}

@naked
export fn floorl() void {
    #asm(
        \\fldt (%rdx)
        \\callq bs_x87_floor
        \\fstpt (%rcx)
        \\movq %rcx, %rax
        \\retq
    );
}

@naked
export fn ceill() void {
    #asm(
        \\fldt (%rdx)
        \\callq bs_x87_ceil
        \\fstpt (%rcx)
        \\movq %rcx, %rax
        \\retq
    );
}

@naked
export fn truncl() void {
    #asm(
        \\fldt (%rdx)
        \\callq bs_x87_trunc
        \\fstpt (%rcx)
        \\movq %rcx, %rax
        \\retq
    );
}

@naked
export fn roundl() void {
    #asm(
        \\fldt (%rdx)
        \\callq bs_x87_round
        \\fstpt (%rcx)
        \\movq %rcx, %rax
        \\retq
    );
}

// y, x：本体要 st(0) = x、st(1) = y
@naked
export fn atan2l() void {
    #asm(
        \\fldt (%rdx)
        \\fldt (%r8)
        \\callq bs_x87_atan2
        \\fstpt (%rcx)
        \\movq %rcx, %rax
        \\retq
    );
}

// x, y：本体要 st(0) = x、st(1) = y
@naked
export fn powl() void {
    #asm(
        \\fldt (%r8)
        \\fldt (%rdx)
        \\callq bs_x87_pow
        \\fstpt (%rcx)
        \\movq %rcx, %rax
        \\retq
    );
}

// a·b + c：x87 没有融合乘加，按整数精确算（quad.bsl 的 bs_fma80(结果, a, b, c)：寄存器正好同 mingw 传 fmal 的，返回结果的地址）
@naked
export fn fmal() void {
    #asm(
        \\jmp bs_fma80
    );
}
