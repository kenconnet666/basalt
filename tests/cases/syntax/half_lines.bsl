// 正写着的几行：行尾单剩一个 . 的各报各的一条，下一行照常分析（2026-12-28：编辑器里接连几行没写完时，中间几行的补全全空）
const Kind = enum { red, green };

fn half(k: Kind, n: u32) u32 {
    const a: Kind = . // #error(P001): expected a name after this '.'
    switch (k) { .red => {}, .green => {} }
    n. // #error(P001): expected a name after this '.'
    const m = n?. // #error(P001): expected a name after this '.'
    const b = n +
    const c = n; // #error(P001): expected an expression
    return c;
}

fn chain(s: []const u8) []const u8 { // 换行接着写的链，. 在下一行开头
    return s
        .trim()
        .trim_end();
}
