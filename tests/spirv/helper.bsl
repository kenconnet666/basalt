import std.gpu;

fn twice(buf: gpu.RwBuffer(f32), i: usize) void {
    buf[i] = buf[i] * 2.0;
}

fn sum3(src: gpu.Buffer(f32), i: usize) f32 {
    return src[i] + src[i + 1] + src[i + 2];
}

@kernel(64)
pub fn run(out: gpu.RwBuffer(f32), src: gpu.Buffer(f32)) void {
    const i = gpu.global_id().x;
    out[i] = sum3(src, i);
    twice(out, i);
}
