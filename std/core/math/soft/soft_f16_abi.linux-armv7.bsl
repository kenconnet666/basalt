// 32 位 ARM 的 Linux 上 LLVM 的半精度转换入口：libgcc 的 __gnu_h2f_ieee / __gnu_f2h_ieee（普通的 C 约定：硬浮点上 f32 在 s0）、
// RTABI 的 __aeabi_*（参数走整数寄存器，即使目标是 hard-float）。链 C 库时 libgcc 也有前两个：程序自己的先用（静态库按需取，不冲突），
// 不链 C 库时（std.crt）只有这里的。运算只处理位模式，不能用浮点强转再调用自身。
import .soft_float.{Soft};

const Single = Soft(f32);
const Double = Soft(f64);

export fn __gnu_h2f_ieee(bits: u16) f32 {
    return Single.from_rep(Single.extend(f16, bits));
}

export fn __gnu_f2h_ieee(value: f32) u16 {
    return Single.trunc(f16, Single.rep(value));
}

export fn __aeabi_h2f(bits: u32) u32 {
    return Single.extend(f16, #trunc(u16, bits));
}

export fn __aeabi_f2h(bits: u32) u32 {
    return Single.trunc(f16, bits) as u32;
}

// 从双精度一次舍入到半精度（libgcc 也没有）
export fn __aeabi_d2h(bits: u64) u32 {
    return Double.trunc(f16, bits) as u32;
}
