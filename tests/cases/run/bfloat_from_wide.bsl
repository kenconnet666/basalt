// f64 / f128 → bf16（没有硬件 bf16 的平台也不靠 __truncdfbf2）：先向奇数舍入到 f32 再就近舍入，和一次舍入的结果一样。
// 1 + 2^-8 + 2^-30 比 bf16 的 1 和 1 + 2^-7 的中点大一点：先就近舍入到 f32 会落在中点上、再取偶变成 1（两次舍入的错），应该是 1 + 2^-7
// #output: wide to bfloat ok
import std.io;

@inline(.never)
fn from64(x: f64) u16 {
    return #bit_cast(u16, x as bf16);
}

@inline(.never)
fn from128(x: f128) u16 {
    return #bit_cast(u16, x as bf16);
}

pub fn main() !void {
    const trap: f64 = 1.0 + 1.0 / 256.0 + 1.0 / 1073741824.0;
    if (from64(trap) != 0x3f81 or from64(-trap) != 0xbf81) return error.double_rounding;
    if (from64(1.0 + 1.0 / 256.0) != 0x3f80 or from64(1.0 + 3.0 / 256.0) != 0x3f82) return error.tie_even;
    if (from64(1.0) != 0x3f80 or from64(0.1) != 0x3dcd) return error.plain;
    if (from64(1e300) != 0x7f80 or from64(-1e300) != 0xff80 or from64(1e-300) != 0) return error.range;
    const inf = #bit_cast(f64, 0x7ff0000000000000 as u64);
    if (from64(inf) != 0x7f80 or (from64(inf - inf) & 0x7fff) <= 0x7f80) return error.special;
    if (from128(trap as f128) != 0x3f81 or from128(0.1) != 0x3dcd) return error.wide;
    io.println("wide to bfloat ok");
}
