// 裸的 wasm64 的堆（memory.grow 的分配器）：小块、大块、放掉再用、对齐分配、增长、realloc 式的拷贝；在 Node 里跑（tools/ci/wasm_run.mjs）
// #targets: wasm64-none, wasm32-none
// #release
// #output: small ok
// #output: reuse ok
// #output: large ok
// #output: align ok
// #output: grow ok
import std.wasm;
import std.core.mem;

pub fn main() void {
    const a = mem.c_allocator();
    // 小块：写读、不同块互不覆盖
    const x = mem.alloc(a, u32, 100);
    const y = mem.alloc(a, u32, 100);
    for i in [0..100) { x[i] = i as u32; y[i] = (i as u32) * 3; }
    var ok = true;
    for i in [0..100) { if (x[i] != i as u32 or y[i] != (i as u32) * 3) ok = false; }
    if (ok) wasm.print("small ok\n");
    // 放掉再要同样大小：用回放掉的那块
    const px = #int_from_ptr(x.ptr);
    mem.free(a, x);
    const z = mem.alloc(a, u32, 100);
    if (#int_from_ptr(z.ptr) == px) wasm.print("reuse ok\n");
    mem.free(a, z);
    mem.free(a, y);
    // 大块：几百 KiB（要 memory.grow）
    const big = mem.alloc(a, u8, 300 * 1024);
    big[0] = 1;
    big[big.len - 1] = 2;
    if (big[0] == 1 and big[big.len - 1] == 2) wasm.print("large ok\n");
    mem.free(a, big);
    // 对齐：64 字节对齐的块
    const al = a.alloc(64, 64).!;
    if (#int_from_ptr(al) % 64 == 0) wasm.print("align ok\n");
    a.free(al, 64, 64);
    // 连续要很多块（多次 memory.grow），都要得到
    var n: usize = 0;
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        const p = a.alloc(64 * 1024, 16) ?? break;
        p[0] = 7;
        n += 1;
    }
    if (n == 200) wasm.print("grow ok\n");
}
