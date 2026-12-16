// LZ77 的往回拷（inflate 和 zstd 的解压共用）。

// 往回 dist 拷 len 个字节到 out[wpos..]；距离够远时按 16 / 8 字节一拷（会多写最多 15 个字节，调用的一边要在窗口后面留余量）。
// 匹配大多很短：第一块不判断直接拷，后面的循环不展开（展开了算趟数、收尾的分支比拷的还多）
@inline(.always)
pub fn copy_match(out: [*]u8, wpos: usize, dist: usize, len: usize) void {
    const dst = out + wpos;
    const src = out + (wpos - dist);
    if (dist >= 16) {
        #store(dst, #load(#Vector(16, u8), src));
        var k: usize = 16;
        @unroll(1) while (k < len) : (k += 16) #store(dst + k, #load(#Vector(16, u8), src + k));
    } else if (dist >= 8) {
        #store(dst, #load(#Vector(8, u8), src));
        var k: usize = 8;
        @unroll(1) while (k < len) : (k += 8) #store(dst + k, #load(#Vector(8, u8), src + k));
    } else if (dist == 1) {
        const v = #splat(#Vector(16, u8), src[0]);
        var k: usize = 0;
        @unroll(1) while (k < len) : (k += 16) #store(dst + k, v);
    } else {
        @vectorize(false) @unroll(1) for k in [0..len) { dst[k] = src[k]; }
    }
}

// 拷 len 个字节（不重叠），按 16 字节一拷：两边都要在后面留 15 个字节的余量（多读、多写的不算数）
@inline(.always)
pub fn copy_wild(dst: [*]u8, src: [*]const u8, len: usize) void {
    #store(dst, #load(#Vector(16, u8), src));
    var k: usize = 16;
    @unroll(1) while (k < len) : (k += 16) #store(dst + k, #load(#Vector(16, u8), src + k));
}
