// @kernel 的参数和返回（syntax.md 第 19.2 节）：缓冲（描述符集 0 的绑定）或者 32 / 64 位的数（push constant，一共不过 128 字节），返回 void
import std.gpu;

@kernel(64)
pub fn axpy(out: gpu.RwBuffer(f32), x: gpu.Buffer(f32), a: f32, n: u32, seed: u64, scale: f64) void {
    const i = gpu.global_id().x;
    if (i < n) out[i] = a * x[i] + (seed as f32) * (scale as f32);
}

@kernel(64)
pub fn narrow(out: gpu.RwBuffer(u8), b: u8) void { // #error(S025): a kernel parameter is a gpu.Buffer / gpu.RwBuffer, or a 32- or 64-bit number (a push constant), not u8
    out[0] = b;
}

@kernel(64)
pub fn returns(out: gpu.RwBuffer(u32)) u32 { // #error(S025): a kernel returns void
    out[0] = 1;
    return 0;
}

@kernel(1)
pub fn too_many(out: gpu.RwBuffer(u64), a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, h: u64, i: u64, j: u64, k: u64, l: u64, m: u64, n: u64, o: u64, p: u64, q: u32) void { // #error(S025): take at most 128 bytes
    out[0] = a + b + c + d + e + f + g + h + i + j + k + l + m + n + o + p + q;
}
