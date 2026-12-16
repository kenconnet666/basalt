// 这些函数同时交给 LLVM 和自研对象写出器，两次链接同一个 C 调用程序。
const Small = struct { lo: u32, hi: u32 };
const Odd = struct { bytes: [7]u8 };
const Triple = struct { a: i32, b: i32, c: i32 };
const Pair = struct { lo: u64, hi: u64 };
const Wide = struct { x: u64, y: u64, z: u64 };
const Large = struct { words: [40]u64 };

extern fn c_small(k: u32, v: Small) Small;
extern fn c_odd(v: Odd) Odd;
extern fn c_triple(v: Triple, k: i32) Triple;
extern fn c_pressure(a: u64, b: u64, c: u64, d: u64, e: u64, v: Pair, last: u64) Pair;
extern fn c_wide(v: Wide, k: u64) Wide;
extern fn c_large(v: Large, k: u64) Large;
extern fn c_finish(v: Wide, original: Wide) u64;

export fn abi_small(input: Small, k: u32) Small {
    const changed = c_small(k, input);
    return changed;
}

export fn abi_odd(input: Odd) Odd {
    const changed = c_odd(input);
    const again = c_odd(changed);
    return again;
}

export fn abi_triple(input: Triple, k: i32) Triple {
    const changed = c_triple(input, k);
    return changed;
}

export fn abi_pressure(a: u64, b: u64, c: u64, d: u64, e: u64, input: Pair, last: u64) Pair {
    const changed = c_pressure(e, d, c, b, a, input, last);
    return changed;
}

export fn abi_wide(input: Wide, k: u64) Wide {
    const changed = c_wide(input, k);
    return changed;
}

export fn abi_finish(input: Wide, k: u64) u64 {
    const changed = c_wide(input, k);
    const value = c_finish(changed, input);
    return value;
}

export fn abi_large(input: Large, k: u64) Large {
    const changed = c_large(input, k);
    return changed;
}

export fn abi_identity(input: Pair) Pair {
    return input;
}

// 跨四页还有七个尾字节，检查倒序复制循环及尾部读写。
const Pages = struct { bytes: [16391]u8 };
extern fn c_pages(input: Pages, k: u64) Pages;

export fn abi_pages(input: Pages, k: u64) Pages {
    const changed = c_pages(input, k);
    return changed;
}

// 同时保留返回值和传出副本，使分配量超过 Windows 短格式能描述的范围。
const Deep = struct { words: [32769]u64 };
extern fn c_make(k: u64) Deep;
extern fn c_check(value: Deep) u64;

export fn abi_deep(k: u64) u64 {
    const value = c_make(k);
    const result = c_check(value);
    return result;
}

// 同一个叶函数展开两次，第一次还有中间层。用外部调用保留各层可观察的同名局部量。
extern fn c_advance(value: u64) u64;
extern fn c_capture(value: u64) u64;
@inline(.always)
fn leaf(x: u64) u64 {
    const same = c_advance(x);
    const seen = c_capture(same);
    return seen;
}
@inline(.always)
fn middle(x: u64) u64 {
    const same = c_advance(x);
    const seen = leaf(same);
    return seen;
}

export fn abi_inline(input: u64) u64 {
    const same = c_advance(input);
    const first = middle(same);
    const second = leaf(first);
    return second;
}

import .aggregate_inner;

export fn abi_cross(input: u64) u64 {
    const same = c_advance(input);
    const first = aggregate_inner.middle(same);
    const second = aggregate_inner.leaf(first);
    return second;
}
