// Linux 的部分目标没有 __truncsfbf2 或 bf16 的选指规则。用原始位模式核对转换本身。
// #only: linux
// #output: bfloat bits ok
import std.io;

@inline(.never)
fn narrow(bits: u32) u16 {
    return #bit_cast(u16, #bit_cast(f32, bits) as bf16);
}

@inline(.never)
fn widen(bits: u16) u32 {
    return #bit_cast(u32, #bit_cast(bf16, bits) as f32);
}

@inline(.never)
fn from_half(bits: u16) u16 {
    return #bit_cast(u16, #bit_cast(f16, bits) as bf16);
}

@inline(.never)
fn to_half(bits: u16) u16 {
    return #bit_cast(u16, #bit_cast(bf16, bits) as f16);
}

pub fn main() anyerror!void {
    if (from_half(0x3e00) != 0x3fc0 or to_half(0x3fc0) != 0x3e00) return error.half;
    if (narrow(0x3f808000) != 0x3f80 or narrow(0x3f818000) != 0x3f82) return error.tie;
    if (narrow(0x00008000) != 0 or narrow(0x00008001) != 1) return error.tiny;
    if (narrow(0x7f7fffff) != 0x7f80 or (narrow(0xff800001) & 0x7fff) <= 0x7f80) return error.special;
    for i in [0..65536) {
        const bits = i as u16;
        const wide = widen(bits);
        if ((bits & 0x7fff) > 0x7f80) {
            if ((wide & 0x7fffffff) <= 0x7f800000) return error.nan;
        } else {
            if (wide != (bits as u32) << 16 or narrow(wide) != bits) return error.roundtrip;
        }
    }
    io.println("bfloat bits ok");
}
