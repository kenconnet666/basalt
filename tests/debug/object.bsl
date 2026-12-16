// 与 selfhost/object/test.bsl 的双 ABI 指令样例对应。两个编译单元用不同的函数验证合并后的地址。
extern fn object_external(value: i32) i32;

export fn object_branch(x: i32) i32 {
    const next = x +% 3;
    if (next < 0) return next;
    return object_external(next);
}

export fn object_second(x: i32) i32 {
    const next = x +% 3;
    if (next < 0) return next;
    return object_external(next);
}

export fn object_mix(small: i8, digit: u8, delta: i16, count: u16, offset: i32, mask: u32, big: i64, wide: u64) u64 {
    const total = (small as i64) +% (digit as i64) +% delta +% (count as i64) +% offset +% (mask as i64) +% big +% #bit_cast(i64, wide);
    return #bit_cast(u64, total) ^ 85;
}

export fn object_scope(seed: i32) i32 {
    var result = seed;
    {
        const first = seed +% 1;
        {
            const child = first +% 4;
            result +%= child;
        }
    }
    {
        const second = seed -% 2;
        result -%= second;
    }
    return result;
}
