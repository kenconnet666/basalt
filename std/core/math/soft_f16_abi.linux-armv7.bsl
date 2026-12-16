// ARM RTABI 的参数走整数寄存器，即使目标是 hard-float。
// 此处的 libgcc 已有 h2f、f2h，缺少从双精度一次舍入到半精度的 d2h。
import .soft_float.{Soft};

export fn __aeabi_d2h(bits: u64) u32 {
    return Soft(f64).trunc(f16, bits) as u32;
}
