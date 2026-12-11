//! 格式化（docs/std.md 第 5 节、syntax.md 第 15 节）：插值字符串 $"…" 的实现。$"…" 的类型是 Interp（编译器认），
//! 交给收它的 inline fn（io.print、w.print）贴进来，#write(w, s) 展开成一串写入：字面的一段 w.write(…)，洞按类型调这里的 write_*，
//! 格式（{x:>8}、{avg:.2}、{n:08x}）编译期拆成 Spec。输出不看区域设置（小数点永远是 .）；NaN / 无穷写成 nan / inf。
//! 浮点现在借 C 的 snprintf 找最短的、读回来一样的写法（第五批换成 Ryu）。
//! 写成字符串的 buf_print / alloc_print 在 print.bsl，解析数的 parse_int / parse_f64 在 parse.bsl（分开放：用到才检查、才生成）。

import std.io;

pub import .print.{buf_print, alloc_print};
pub import .parse.{ParseError, parse_int, parse_f64, parse_f32};

/// 插值字符串的类型：只在编译期有（编译器认）。参数写这个类型的 inline fn 调用时贴进来
pub const Interp = struct {};

/// 格式：[[填充]对齐][+][0][宽度][.精度][x X b o]；全 0 是没写格式
pub const Spec = struct {
    width: u32 = 0,
    precision: u32 = 0,
    has_precision: bool = false,
    fill: u8 = 0, // 0 是空格
    align: u8 = 0, // '<' '>' '^'；0 是数右对齐、别的左对齐
    base: u8 = 0, // 2 / 8 / 16；0 是十进制
    upper: bool = false,
    plus: bool = false, // 正数也写 +
    zero: bool = false, // 数的前面补 0（在正负号后面）
};

extern fn bs_format_float(buf: [*]u8, cap: usize, v: f64, bits: u32, precision: i32) usize;

/// 字符串；精度是最多写几个字节。{s:x} / {s:X}：每个字节写两位十六进制（摘要、二进制数据），精度是最多写几个字节
pub fn write_str(w: io.Writer, s: []const u8, spec: Spec) io.Error!void {
    const body = if (spec.has_precision and spec.precision < s.len) s[0..spec.precision] else s;
    if (spec.base != 16) return pad(w, "", body, spec, false);
    const width = body.len * 2;
    const gap = if (spec.width > width) spec.width - width else 0;
    const fill_char: u8 = if (spec.fill == 0) ' ' else spec.fill;
    const before: usize = if (spec.align == '>') gap else if (spec.align == '^') gap / 2 else 0;
    try fill(w, fill_char, before);
    const digits = if (spec.upper) "0123456789ABCDEF" else "0123456789abcdef";
    var chunk: [64]u8 = undefined;
    var i: usize = 0;
    while (i < body.len) { // 一次写 32 个字节
        const n = #min(body.len - i, chunk.len / 2);
        for (0..n) |k| {
            chunk[2 * k] = digits[body[i + k] >> 4];
            chunk[2 * k + 1] = digits[body[i + k] & 0xf];
        }
        try w.write(chunk[0 .. 2 * n]);
        i += n;
    }
    return fill(w, fill_char, gap - before);
}

pub fn write_bool(w: io.Writer, b: bool, spec: Spec) io.Error!void {
    return write_str(w, if (b) "true" else "false", spec);
}

pub fn write_uint(w: io.Writer, v: u64, spec: Spec) io.Error!void {
    var buf: [64]u8 = undefined;
    const digits = to_digits(&buf, v, spec);
    return pad(w, if (spec.plus) "+" else "", digits, spec, true);
}

pub fn write_int(w: io.Writer, v: i64, spec: Spec) io.Error!void {
    var buf: [64]u8 = undefined;
    // 负数的绝对值：-(v + 1) + 1，INT64_MIN 也装得下
    const magnitude: u64 = if (v < 0) ((-(v + 1)) as u64) + 1 else v as u64;
    const digits = to_digits(&buf, magnitude, spec);
    return pad(w, if (v < 0) "-" else if (spec.plus) "+" else "", digits, spec, true);
}

/// 浮点：没写精度时是最短的、读回来一样的写法（f32 按 f32 的精度找，3.14 还是 3.14）
pub fn write_f64(w: io.Writer, v: f64, spec: Spec) io.Error!void {
    return write_float(w, v, 64, spec);
}

pub fn write_f32(w: io.Writer, v: f32, spec: Spec) io.Error!void {
    return write_float(w, v, 32, spec);
}

fn write_float(w: io.Writer, v: f64, bits: u32, spec: Spec) io.Error!void {
    var buf: [400]u8 = undefined;
    const precision: i32 = if (spec.has_precision) #min(spec.precision, 300) as i32 else -1;
    const n = bs_format_float(&buf, buf.len, v, bits, precision);
    const text = buf[0..n];
    if (n > 0 and text[0] == '-') return pad(w, "-", text[1..], spec, true);
    return pad(w, if (spec.plus and text[0] != 'n') "+" else "", text, spec, true);
}

// 数写进 buf 的末尾（按 spec 的进制），返回写好的那一段
fn to_digits(buf: *[64]u8, v: u64, spec: Spec) []u8 {
    const base: u64 = if (spec.base == 0) 10 else spec.base;
    const letters: u8 = if (spec.upper) 'A' else 'a';
    var i: usize = buf.len;
    var n = v;
    while (true) {
        i -= 1;
        const d = #trunc(u8, n % base);
        buf[i] = if (d < 10) '0' + d else letters + (d - 10);
        n /= base;
        if (n == 0) break;
    }
    return buf[i..];
}

// 前缀（正负号）+ 正文，按宽度补齐：数默认右对齐、补 0 的补在正负号后面；字符串默认左对齐
fn pad(w: io.Writer, sign: []const u8, body: []const u8, spec: Spec, numeric: bool) io.Error!void {
    const len = sign.len + body.len;
    if (spec.width <= len) {
        if (sign.len > 0) try w.write(sign);
        return w.write(body);
    }
    const gap = spec.width - len;
    if (numeric and spec.zero and spec.align == 0) {
        if (sign.len > 0) try w.write(sign);
        try fill(w, '0', gap);
        return w.write(body);
    }
    const fill_char: u8 = if (spec.fill == 0) ' ' else spec.fill;
    const align: u8 = if (spec.align != 0) spec.align else if (numeric) '>' else '<';
    const before: usize = if (align == '<') 0 else if (align == '^') gap / 2 else gap;
    try fill(w, fill_char, before);
    if (sign.len > 0) try w.write(sign);
    try w.write(body);
    return fill(w, fill_char, gap - before);
}

fn fill(w: io.Writer, c: u8, n: usize) io.Error!void {
    var chunk: [16]u8 = undefined;
    for (0..chunk.len) |i| chunk[i] = c;
    var left = n;
    while (left > 0) {
        const k = if (left < chunk.len) left else chunk.len;
        try w.write(chunk[0..k]);
        left -= k;
    }
}
