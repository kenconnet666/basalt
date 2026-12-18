//! C 库的字符串函数。memcpy、memmove、memset 在 memory.bsl（x86_64 用 rep movsb：memory.x86_64.bsl）。

export fn strcmp(a: [*:0]const u8, b: [*:0]const u8) i32 {
    var i: usize = 0;
    while (a[i] != 0 and a[i] == b[i]) i += 1;
    return a[i] as i32 - b[i] as i32;
}

export fn strncmp(a: [*]const u8, b: [*]const u8, n: usize) i32 {
    for i in [0..n) {
        if (a[i] != b[i] or a[i] == 0) return a[i] as i32 - b[i] as i32;
    }
    return 0;
}

// LLVM 在 Linux 上把只和 0 比的 memcmp 换成 bcmp
export fn bcmp(a: [*]const u8, b: [*]const u8, n: usize) i32 {
    for i in [0..n) {
        if (a[i] != b[i]) return 1;
    }
    return 0;
}
