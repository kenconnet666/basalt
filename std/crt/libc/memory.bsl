//! memcpy、memmove、memset：不链 C 库时（Linux、Windows）。x86_64 是按长度分档的汇编（小块头尾重叠着拷、大块 rep movsb）：memory.linux-x86_64.bsl（System V）、
//! memory.windows-x86_64.bsl（Win64）。这个模块的函数带 "no-builtins"（运行时的模块）：
//! 循环不会被换成调它们自己。两边都按 8 字节对齐时一次拷 8 个字节，剩下的逐字节

fn aligned(a: usize, b: usize) bool {
    return (a | b) & 7 == 0;
}

export fn memcpy(dst: [*]u8, src: [*]const u8, n: usize) [*]u8 {
    var i: usize = 0;
    if (aligned(#int_from_ptr(dst), #int_from_ptr(src))) {
        const d: [*]u64 = #ptr_from_int([*]u64, #int_from_ptr(dst));
        const s: [*]const u64 = #ptr_from_int([*]const u64, #int_from_ptr(src));
        const words = n / 8;
        for k in [0..words) { d[k] = s[k]; }
        i = words * 8;
    }
    while (i < n) : (i += 1) dst[i] = src[i];
    return dst;
}

// 重叠时：目标在源的前面从前往后拷（同 memcpy），在后面从后往前拷
export fn memmove(dst: [*]u8, src: [*]const u8, n: usize) [*]u8 {
    if (#int_from_ptr(dst) <= #int_from_ptr(src)) return memcpy(dst, src, n);
    var i = n;
    if (aligned(#int_from_ptr(dst), #int_from_ptr(src))) {
        while (i % 8 != 0) {
            i -= 1;
            dst[i] = src[i];
        }
        const d: [*]u64 = #ptr_from_int([*]u64, #int_from_ptr(dst));
        const s: [*]const u64 = #ptr_from_int([*]const u64, #int_from_ptr(src));
        var k = i / 8;
        while (k > 0) {
            k -= 1;
            d[k] = s[k];
        }
        return dst;
    }
    while (i > 0) {
        i -= 1;
        dst[i] = src[i];
    }
    return dst;
}

export fn memset(dst: [*]u8, byte: i32, n: usize) [*]u8 {
    const b = #trunc(u8, byte);
    var i: usize = 0;
    if (#int_from_ptr(dst) & 7 == 0) {
        const d: [*]u64 = #ptr_from_int([*]u64, #int_from_ptr(dst));
        const pattern = (b as u64) *% 0x0101010101010101;
        const words = n / 8;
        for k in [0..words) { d[k] = pattern; }
        i = words * 8;
    }
    while (i < n) : (i += 1) dst[i] = b;
    return dst;
}
