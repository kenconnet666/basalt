// bf16 的运算、比较、数学内建、和整数互转、向量：没有 bf16 指令的目标（s390x、ppc64le、mips64el、riscv64……）放宽到 f32 算，
// 直接给 LLVM 的 bfloat 运算有的后端选不了指令
// #output: bfloat ops ok
import std.io;

const V4 = #Vector(4, bf16);

@inline(.never)
fn arith(a: bf16, b: bf16) [4]bf16 {
    return .{ a + b, a - b, a * b, a / b };
}

@inline(.never)
fn compare(a: bf16, b: bf16) [6]bool {
    return .{ a == b, a != b, a < b, a <= b, a > b, a >= b };
}

@inline(.never)
fn lanes(a: V4, b: V4) V4 {
    return -(a * b + a);
}

pub fn main() !void {
    const a = #black_box(1.5 as bf16); // 运行时才知道，不在编译期算掉
    const h = #black_box(0.5 as bf16);
    const r = arith(a, h);
    if (r[0] != 2.0 or r[1] != 1.0 or r[2] != 0.75 or r[3] != 3.0 or -a != -1.5) return error.arith;
    // 舍入到偶：1 + 2^-8 是 1 和 1 + 2^-7 的中点
    if (#bit_cast(u16, arith(1.0, 0.00390625)[0]) != 0x3f80 or #bit_cast(u16, arith(1.0078125, 0.00390625)[0]) != 0x3f82) return error.round;
    const c = compare(a, h);
    if (c[0] or !c[1] or c[2] or c[3] or !c[4] or !c[5]) return error.compare;
    const nan = arith(0.0, 0.0)[3];
    const n = compare(nan, nan);
    if (n[0] or !n[1] or n[2] or n[3] or n[4] or n[5]) return error.nan;
    const b = #black_box(4.0 as bf16);
    if (#sqrt(b) != 2.0 or #abs(-a) != 1.5 or #floor(a) != 1.0 or #max(a, b) != 4.0 or #fma(a, b, a) != 7.5) return error.math;
    const k = #black_box(-3 as i32);
    const big = #black_box(16842753 as u32); // 2^24 + 2^16 + 1：先就近舍入到 f32 会落在中点上
    if ((k as bf16) != -3.0 or (arith(b, b)[0] as i32) != 8 or #bit_cast(u16, big as bf16) != 0x4b81) return error.int;
    const wide = #black_box(72339069014638593 as u64); // 2^56 + 2^48 + 1：到 f64 就已经装不下
    const minus = #black_box(-72339069014638593 as i64);
    const even = #black_box(72339069014638592 as u64); // 正好在中点
    if (#bit_cast(u16, wide as bf16) != 0x5b81 or #bit_cast(u16, minus as bf16) != 0xdb81 or #bit_cast(u16, even as bf16) != 0x5b80) return error.wide_int;
    const v = lanes(V4{ 1.0, 2.0, 3.0, 4.0 }, #splat(V4, b));
    if (v[0] != -5.0 or v[3] != -20.0 or #reduce_add(v) != -50.0 or #reduce_max(v) != -5.0) return error.vector;
    io.println("bfloat ops ok");
}
