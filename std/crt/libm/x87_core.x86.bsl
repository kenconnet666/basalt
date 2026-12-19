//! long double（x87 的 80 位，f80）的数学函数的本体（x86_64、i686 共用）：都用 x87 自己的指令（fsin、fcos、fptan、fpatan、fyl2x、f2xm1、fscale、
//! frndint、fprem1）。约定：参数在 x87 的寄存器栈上（一元的在 st(0)；二元的见各函数），结果留在 st(0)、栈上只剩它。
//! 整段写成汇编：自己的后端不做 f80 的 C 调用约定和运算（std 别处也就不用依赖 LLVM 编这些）。按 C 的调用约定接进来的在
//! x87.linux-x86_64.bsl（System V）/ x87.windows-x86_64.bsl（mingw）。精度：x87 的超越函数指令内部按 80 位算，误差在一两个末位（同 glibc 的 i386 版）。

import builtin;

// sin、cos、tan：参数超出 ±2^63 时（C2 置位）先按 2π 用 fprem1 约减再算
@naked
export fn bs_x87_sin() void {
    #asm(
        \\fsin
        \\fnstsw %ax
        \\testl $0x400, %eax
        \\jz 1f
        \\fldpi
        \\fadd %st(0), %st
        \\fxch %st(1)
        \\2:
        \\fprem1
        \\fnstsw %ax
        \\testl $0x400, %eax
        \\jnz 2b
        \\fstp %st(1)
        \\fsin
        \\1:
        \\ret
    );
}

@naked
export fn bs_x87_cos() void {
    #asm(
        \\fcos
        \\fnstsw %ax
        \\testl $0x400, %eax
        \\jz 1f
        \\fldpi
        \\fadd %st(0), %st
        \\fxch %st(1)
        \\2:
        \\fprem1
        \\fnstsw %ax
        \\testl $0x400, %eax
        \\jnz 2b
        \\fstp %st(1)
        \\fcos
        \\1:
        \\ret
    );
}

// fptan 算成了会再压一个 1.0：弹掉
@naked
export fn bs_x87_tan() void {
    #asm(
        \\fptan
        \\fnstsw %ax
        \\testl $0x400, %eax
        \\jz 1f
        \\fldpi
        \\fadd %st(0), %st
        \\fxch %st(1)
        \\2:
        \\fprem1
        \\fnstsw %ax
        \\testl $0x400, %eax
        \\jnz 2b
        \\fstp %st(1)
        \\fptan
        \\1:
        \\fstp %st(0)
        \\ret
    );
}

// atan2(y, x)：st(0) = x、st(1) = y（fpatan 算 st(1) / st(0) 的反正切，象限按两个的符号）
@naked
export fn bs_x87_atan2() void {
    #asm(
        \\fpatan
        \\ret
    );
}

@naked
export fn bs_x87_atan() void {
    #asm(
        \\fld1
        \\fpatan
        \\ret
    );
}

// asin(x) = atan2(x, sqrt((1 - x)(1 + x)))：在 ±1 附近不丢精度
@naked
export fn bs_x87_asin() void {
    #asm(
        \\fld %st(0)
        \\fld1
        \\fsub %st(1), %st
        \\fld1
        \\fadd %st(2), %st
        \\fmulp %st, %st(1)
        \\fsqrt
        \\fpatan
        \\fstp %st(1)
        \\ret
    );
}

// acos(x) = atan2(sqrt((1 - x)(1 + x)), x)
@naked
export fn bs_x87_acos() void {
    #asm(
        \\fld %st(0)
        \\fld1
        \\fsub %st(1), %st
        \\fld1
        \\fadd %st(2), %st
        \\fmulp %st, %st(1)
        \\fsqrt
        \\fxch %st(1)
        \\fpatan
        \\fstp %st(1)
        \\ret
    );
}

// log2(x) = 1 · log2(x)（fyl2x 算 st(1) · log2 st(0)）；ln、lg 换成 ln 2、lg 2
@naked
export fn bs_x87_log2() void {
    #asm(
        \\fld1
        \\fxch %st(1)
        \\fyl2x
        \\ret
    );
}

@naked
export fn bs_x87_log() void {
    #asm(
        \\fldln2
        \\fxch %st(1)
        \\fyl2x
        \\ret
    );
}

@naked
export fn bs_x87_log10() void {
    #asm(
        \\fldlg2
        \\fxch %st(1)
        \\fyl2x
        \\ret
    );
}

// 2^x：x = n + f（n 是最近的整数，|f| ≤ 0.5），2^f - 1 用 f2xm1、乘 2^n 用 fscale；±∞ 单独（∞ - ∞ 是 NaN）
@naked
export fn bs_x87_exp2() void {
    #asm(
        \\fxam
        \\fnstsw %ax
        \\movl %eax, %edx
        \\andl $0x4500, %edx
        \\cmpl $0x500, %edx
        \\jne 1f
        \\testl $0x200, %eax
        \\jz 2f
        \\fstp %st(0)
        \\fldz
        \\2:
        \\ret
        \\1:
        \\fld %st(0)
        \\frndint
        \\fxch %st(1)
        \\fsub %st(1), %st
        \\f2xm1
        \\fld1
        \\faddp %st, %st(1)
        \\fscale
        \\fstp %st(1)
        \\ret
    );
}

// e^x = 2^(x · log2 e)
@naked
export fn bs_x87_exp() void {
    #asm(
        \\fldl2e
        \\fmulp %st, %st(1)
        \\jmp bs_x87_exp2
    );
}

// pow(x, y)：st(0) = x、st(1) = y。y 是 0、x 是 1 时是 1（NaN 也是）；x 是负数时 y 要是整数（不是给 NaN），奇数时结果取负；
// |x| 是 1 时是 1（±∞ 次方）；别的是 2^(y · log2 |x|)
@naked
export fn bs_x87_pow() void {
    #asm(
        \\fldz
        \\fucomip %st(2), %st
        \\jp 1f
        \\jne 1f
        \\fstp %st(0)
        \\fstp %st(0)
        \\fld1
        \\ret
        \\1:
        \\fld1
        \\fucomip %st(1), %st
        \\jp 2f
        \\jne 2f
        \\fstp %st(0)
        \\fstp %st(0)
        \\fld1
        \\ret
        \\2:
        \\fldz
        \\fucomip %st(1), %st
        \\jbe 5f
        \\fld %st(1)
        \\frndint
        \\fucomip %st(2), %st
        \\jp 8f
        \\jne 8f
        \\fabs
        \\fld %st(1)
        \\fld1
        \\fchs
        \\fxch %st(1)
        \\fscale
        \\fstp %st(1)
        \\fld %st(0)
        \\frndint
        \\fucomip %st(1), %st
        \\fstp %st(0)
        \\je 5f
        \\fld1
        \\fucomip %st(1), %st
        \\je 6f
        \\fyl2x
        \\call bs_x87_exp2
        \\fchs
        \\ret
        \\6:
        \\fstp %st(0)
        \\fstp %st(0)
        \\fld1
        \\fchs
        \\ret
        \\5:
        \\fabs
        \\fld1
        \\fucomip %st(1), %st
        \\jp 4f
        \\je 7f
        \\4:
        \\fyl2x
        \\jmp bs_x87_exp2
        \\7:
        \\fstp %st(0)
        \\fstp %st(0)
        \\fld1
        \\ret
        \\8:
        \\fstp %st(0)
        \\fstp %st(0)
        \\fldz
        \\fdiv %st(0), %st
        \\ret
    );
}

// 按舍入方式取整：edx 是控制字里的舍入位（向下 0x400、向上 0x800、向零 0xc00），算完换回原来的控制字
// （栈上留 8 字节放两个控制字：x86_64、i686 的栈指针不同名，按架构挑一句）
@naked
export fn bs_x87_rint_mode() void {
    #asm(if (builtin.arch == "x86_64") rint_mode64 else rint_mode32);
}

const rint_mode64 =
    \\subq $8, %rsp
    \\fnstcw (%rsp)
    \\movl (%rsp), %eax
    \\andl $0xfffff3ff, %eax
    \\orl %edx, %eax
    \\movl %eax, 4(%rsp)
    \\fldcw 4(%rsp)
    \\frndint
    \\fldcw (%rsp)
    \\addq $8, %rsp
    \\ret
;

const rint_mode32 =
    \\subl $8, %esp
    \\fnstcw (%esp)
    \\movl (%esp), %eax
    \\andl $0xfffff3ff, %eax
    \\orl %edx, %eax
    \\movl %eax, 4(%esp)
    \\fldcw 4(%esp)
    \\frndint
    \\fldcw (%esp)
    \\addl $8, %esp
    \\ret
;

@naked
export fn bs_x87_floor() void {
    #asm(
        \\movl $0x400, %edx
        \\jmp bs_x87_rint_mode
    );
}

@naked
export fn bs_x87_ceil() void {
    #asm(
        \\movl $0x800, %edx
        \\jmp bs_x87_rint_mode
    );
}

@naked
export fn bs_x87_trunc() void {
    #asm(
        \\movl $0xc00, %edx
        \\jmp bs_x87_rint_mode
    );
}

// 四舍五入（一半的远离 0）：t = trunc(x)，|x - t| ≥ 0.5 时 t 往 x 的那边加 1（不用 x + 0.5：0.49999… 加上去会进位）
@naked
export fn bs_x87_round() void {
    #asm(
        \\fld %st(0)
        \\call bs_x87_trunc
        \\fld %st(1)
        \\fsub %st(1), %st
        \\fabs
        \\fld1
        \\fld1
        \\fchs
        \\fxch %st(1)
        \\fscale
        \\fstp %st(1)
        \\fucomip %st(1), %st
        \\fstp %st(0)
        \\jbe 1f
        \\fstp %st(1)
        \\ret
        \\1:
        \\fld1
        \\fldz
        \\fucomip %st(3), %st
        \\jbe 2f
        \\fchs
        \\2:
        \\faddp %st, %st(1)
        \\fstp %st(1)
        \\ret
    );
}
