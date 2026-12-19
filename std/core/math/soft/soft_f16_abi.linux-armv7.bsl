// 32 位 ARM 的 Linux 上 LLVM 的半精度转换入口：libgcc 的 __gnu_h2f_ieee / __gnu_f2h_ieee、RTABI 的 __aeabi_*。
// 都按软浮点的约定（ARM_AAPCS）调，即使目标是 hard-float：f32 的位模式在 r0、结果也在 r0（LLVM 的 RuntimeLibcalls.td：
// “The half <-> float conversion functions are always soft-float”）——所以参数、结果都写成整数，不能写 f32（那是 s0）。链 C 库时 libgcc 也有前两个：程序自己的先用（静态库按需取，不冲突），
// 不链 C 库时（std.crt）只有这里的。运算只处理位模式，不能用浮点强转再调用自身。
import .soft_float.{Soft};

const Single = Soft(f32);
const Double = Soft(f64);

export fn __gnu_h2f_ieee(bits: u32) u32 {
    return Single.extend(f16, #trunc(u16, bits));
}

export fn __gnu_f2h_ieee(bits: u32) u32 {
    return Single.trunc(f16, bits) as u32;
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
