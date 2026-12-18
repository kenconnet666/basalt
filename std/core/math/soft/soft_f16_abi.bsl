// LLVM 的半精度转换入口。保留 f16 签名，由目标决定用浮点寄存器还是整数寄存器。
// 运算只处理位模式，不能用浮点强转再调用自身。
import .soft_float.{Soft};

const Single = Soft(f32);
const Double = Soft(f64);

export fn __extendhfsf2(bits: f16) f32 {
    return Single.from_rep(Single.extend(f16, #bit_cast(u16, bits)));
}

export fn __extendhfdf2(bits: f16) f64 {
    return Double.from_rep(Double.extend(f16, #bit_cast(u16, bits)));
}

export fn __truncsfhf2(value: f32) f16 {
    return #bit_cast(f16, Single.trunc(f16, Single.rep(value)));
}

export fn __truncdfhf2(value: f64) f16 {
    return #bit_cast(f16, Double.trunc(f16, Double.rep(value)));
}
