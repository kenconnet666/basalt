// @kernel 的参数和返回（syntax.md 第 19.2 节）：缓冲（描述符集 0 的绑定）或者 32 / 64 位的数（push constant，一共不过 128 字节），返回 void
import std.gpu;

@kernel(64)
pub fn axpy(out: gpu.RwBuffer(f32), x: gpu.Buffer(f32), a: f32, n: u32, seed: u64, scale: f64) void {
    const i = gpu.global_id().x;
    if (i < n) out[i] = a * x[i] + (seed as f32) * (scale as f32);
}

@kernel(64)
pub fn narrow(out: gpu.RwBuffer(u8), b: u8) void { // #error(S025): a kernel parameter is a gpu.Buffer / gpu.RwBuffer, or a push constant: a 32- or 64-bit number, a vector of them, a '@layout(.std430)' struct, not u8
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

// 结构体、向量当参数：结构体要写明布局；uniform 块是图形着色器的，计算核里就是个参数
const F3 = #Vector(3, f32);

@layout(.std430)
pub const Look = struct { scale: f32, bias: f32 };

pub const Loose = struct { scale: f32 };

@group(0) @binding(0) var look: gpu.Uniform(Look) = undefined;

@kernel(64)
pub fn settings(out: gpu.RwBuffer(f32), how: Look, dir: F3) void {
    out[0] = how.scale * dir.y + look.bias; // uniform 块就是一个值：look.bias 是 look[0].bias
    out[1] = look.nope; // #error(S012): 'nope'
}

@kernel(1)
pub fn loose(out: gpu.RwBuffer(f32), how: Loose) void { // #error(S025): a struct goes to a kernel byte for byte: write '@layout(.std430)' in front of Loose
    out[0] = how.scale;
}

@kernel(1)
pub fn block(out: gpu.RwBuffer(u32), how: gpu.Uniform(Look)) void { // #error(S025): a kernel takes a block of settings as a plain parameter, 'how: Look' (a push constant)
    out[0] = how.scale as u32;
    _ = gpu.atomic_add(&out[0], 1); // #error(S012): it's a builtin, on the address of an element: '#atomic_rmw(&b[i], .add, 1, .relaxed)'
}
