//*
格式化（docs/std.md 第 5 节、syntax.md 第 15 节）：插值字符串 $"…" 的实现。$"…" 的类型是 Interp（编译器认），
交给收它的 fn（io.print、w.print）贴进来，#write(w, s) 展开成一串写入：字面的一段 w.write(…)，洞按类型调这里的 write_*，
格式（{x:>8}、{avg:.2}、{n:08x}）编译期拆成 Spec。输出不看区域设置（小数点永远是 .）；NaN / 无穷写成 nan / inf。
浮点没写精度时是最短的、读回来一样的写法（Ryu，ryu.bsl），按 JavaScript 的规矩排；写了精度的定点小数要按精确的二进制值舍入
（2.675 其实是 2.67499…，.2 得 2.67），所有位宽共用 float_wide.bsl 的精确整数算法。
f16 / bf16 / f80 / f128 走泛型的 write_float（float_wide.bsl：Ryu 的通用版；f80 / f128 的定点自己用大整数算，C 库靠不住）。
写成字符串的 buf_print / alloc_print 在 print.bsl，{v:?} 在 debug.bsl，解析数的 parse_int / parse_float 在 parse.bsl（分开放：用到才检查、才生成）。
*//

import builtin;
import std.core.io;
import std.core.text;

pub import .print.{buf_print, alloc_print};
pub import .parse.{parse_int, parse_float, parse_decimal, parse_exponent, parse_enum, parse_value};
pub import .scan.{scan, Scanned};
pub import .debug.{write, write_debug, write_numbers};
pub import .shown.{bytes, grouped, repeated, Bytes, Grouped, Repeated};
pub import .why.{why, Why};
import .ryu;
import .float_wide as wide;

// 插值字符串的类型：只在编译期有（编译器认）。参数写这个类型的 fn 调用时贴进来
pub const Interp = struct {};

// 格式：[[填充]对齐][+][0][宽度][,][.精度][x X b o e E]；全 0 是没写格式
pub const Spec = struct {
    width: u32 = 0,
    precision: u32 = 0,
    has_precision: bool = false,
    fill: u32 = 0, // 填的那个字的码点（─、█、・ 都行）；0 是空格
    align: u8 = 0, // '<' '>' '^'；0 是数右对齐、别的左对齐
    base: u8 = 0, // 2 / 8 / 16；0 是十进制
    upper: bool = false,
    plus: bool = false, // 正数也写 +
    zero: bool = false, // 数的前面补 0（在正负号后面）
    comma: bool = false, // 十进制的数，小数点前面三位一组隔开：1,234,567.89
    exponent: bool = false, // 浮点写成科学计数法：{x:.3e} 是 1.235e-5；没写精度时位数照最短的写法

    /// 跑起来才知道的格式（配置里的、翻译文件里的）：花括号里冒号后面的那段，">8.2"、"08x"、"─^20"；写错了是 null。
    /// 写得死的直接写在插值里，编译时就查
    pub fn parse(s: []const u8) ?Spec {
        var out = Spec{};
        var i: usize = 0;
        const first = if (s.len == 0) text.Decoded{ .cp = 0, .len = 0, .ok = true } else text.decode(s); // 填的那个字
        if (first.len != 0 and first.len < s.len and s[first.len] in .{ '<', '>', '^' }) {
            out.fill = first.cp;
            out.align = s[first.len];
            i = first.len + 1;
        } else if (s.len != 0 and s[0] in .{ '<', '>', '^' }) {
            out.align = s[0];
            i = 1;
        }
        if (i < s.len and s[i] == '+') { out.plus = true; i += 1; }
        if (i < s.len and s[i] == '0') { out.zero = true; i += 1; }
        while (i < s.len and s[i] in ['0'..'9'] and out.width < 100_000) : (i += 1)
            out.width = out.width * 10 + (s[i] - '0');
        if (i < s.len and s[i] == ',') { out.comma = true; i += 1; }
        if (i < s.len and s[i] == '.') {
            i += 1;
            const from = i;
            out.has_precision = true;
            while (i < s.len and s[i] in ['0'..'9'] and out.precision < 100_000) : (i += 1)
                out.precision = out.precision * 10 + (s[i] - '0');
            if (i == from or (s[from] == '0' and i - from > 1)) return null; // 0.00 是别处的“两位小数”
        }
        if (i < s.len and s[i] in .{ 'x', 'X', 'b', 'o' }) {
            out.base = switch (s[i]) { 'b' => 2, 'o' => 8, else => 16 };
            out.upper = s[i] == 'X';
            i += 1;
        } else if (i < s.len and s[i] in .{ 'e', 'E' }) {
            out.exponent = true;
            out.upper = s[i] == 'E';
            i += 1;
        }
        return if (i == s.len) out else null;
    }
};

// 字符串；宽度照终端里占的列数补，精度是最多写几个字节（不把一个字切成两半）。{s:x} / {s:X}：每个字节写两位十六进制（摘要、二进制数据），精度是最多写几个字节
pub fn write_str(w: io.Writer, s: []const u8, spec: Spec) !void {
    var end = if (spec.has_precision) #min(spec.precision as usize, s.len) else s.len;
    if (spec.base != 16) {
        while (end > 0 and end < s.len and s[end] & 0xC0 == 0x80) end -= 1;
        return pad(w, "", s[0..end], spec, false);
    }
    const body = s[0..end];
    const width = body.len * 2;
    const gap = if (spec.width > width) spec.width - width else 0;
    const fill_char: u32 = if (spec.fill == 0) ' ' else spec.fill;
    const before: usize = if (spec.align == '>') gap else if (spec.align == '^') gap / 2 else 0;
    try fill(w, fill_char, before);
    const digits = if (spec.upper) "0123456789ABCDEF" else "0123456789abcdef";
    var chunk: [64]u8 = undefined;
    var i: usize = 0;
    while (i < body.len) { // 一次写 32 个字节
        const n = #min(body.len - i, chunk.len / 2);
        for k in [0..n) {
            chunk[2 * k] = digits[body[i + k] >> 4];
            chunk[2 * k + 1] = digits[body[i + k] & 0xf];
        }
        try w.write(chunk[0 .. 2 * n]);
        i += n;
    }
    return fill(w, fill_char, gap - before);
}

/// {c:c}：一个字节照原样写（一段 UTF-8 逐个字节打出来还是那段）
pub fn write_byte(w: io.Writer, b: u8, spec: Spec) !void {
    const one = [1]u8{b};
    return pad(w, "", one[0..], spec, false);
}

/// {ch:c}：一个码点写成它的 UTF-8（不合法的写 U+FFFD）
pub fn write_char(w: io.Writer, ch: u32, spec: Spec) !void {
    var buf: [4]u8 = undefined;
    const n = text.encode(ch, &buf);
    return pad(w, "", buf[0..n], spec, false);
}

pub fn write_bool(w: io.Writer, b: bool, spec: Spec) !void {
    return write_str(w, if (b) "true" else "false", spec);
}

pub fn write_uint(w: io.Writer, v: u64, spec: Spec) !void {
    var buf: [64]u8 = undefined;
    const digits = to_digits(&buf, v, spec);
    return pad(w, if (spec.plus) "+" else "", digits, spec, true);
}

pub fn write_int(w: io.Writer, v: i64, spec: Spec) !void {
    var buf: [64]u8 = undefined;
    // 负数的绝对值：-(v + 1) + 1，INT64_MIN 也装得下
    const magnitude: u64 = if (v < 0) ((-(v + 1)) as u64) + 1 else v as u64;
    const digits = to_digits(&buf, magnitude, spec);
    if (v < 0 and spec.width == 0 and !spec.comma and digits.len < buf.len) { // 正负号和数字一次写出去
        const from = buf.len - digits.len - 1;
        buf[from] = '-';
        return w.write(buf[from..]);
    }
    return pad(w, if (v < 0) "-" else if (spec.plus) "+" else "", digits, spec, true);
}

// 比 128 位还宽的（u129 … u8388608）：按值自己的类型展开，一位一位除（宽的除法 LLVM 展开成循环、很慢；多宽是用的人自己定的）。
// 字符放在栈上，按二进制最多的位数留（类型的位数个字节）
pub fn write_uint_wide(w: io.Writer, v: $T, spec: Spec) !void {
    var buf: [#size_of(T) * 8]u8 = undefined;
    const base: T = if (spec.base == 0) 10 else spec.base;
    var i: usize = buf.len;
    var n = v;
    while (true) {
        i -= 1;
        buf[i] = digit_char(#trunc(u8, n % base), spec);
        n /= base;
        if (n == 0) break;
    }
    return pad(w, if (spec.plus) "+" else "", buf[i..], spec, true);
}

// 有符号的：负数按向零取整除，余数是负的、取它的相反数（最小的负数也不溢出）
pub fn write_int_wide(w: io.Writer, v: $T, spec: Spec) !void {
    var buf: [#size_of(T) * 8]u8 = undefined;
    const base: T = if (spec.base == 0) 10 else spec.base;
    var i: usize = buf.len;
    var n = v;
    while (true) {
        i -= 1;
        const r = n % base;
        buf[i] = digit_char(#trunc(u8, if (r < 0) -r else r), spec);
        n /= base;
        if (n == 0) break;
    }
    return pad(w, if (v < 0) "-" else if (spec.plus) "+" else "", buf[i..], spec, true);
}

fn digit_char(d: u8, spec: Spec) u8 {
    return if (d < 10) '0' + d else (if (spec.upper) 'A' else 'a') + (d - 10);
}

// 128 位的（u128 / i128）：另一条路（64 位的不掉进 128 位的除法）
pub fn write_uint128(w: io.Writer, v: u128, spec: Spec) !void {
    var buf: [128]u8 = undefined;
    const digits = to_digits(&buf, v, spec);
    return pad(w, if (spec.plus) "+" else "", digits, spec, true);
}

pub fn write_int128(w: io.Writer, v: i128, spec: Spec) !void {
    var buf: [128]u8 = undefined;
    const magnitude: u128 = if (v < 0) ((-(v + 1)) as u128) + 1 else v as u128;
    const digits = to_digits(&buf, magnitude, spec);
    return pad(w, if (v < 0) "-" else if (spec.plus) "+" else "", digits, spec, true);
}

// 浮点：没写精度时是最短的、读回来一样的写法（f32 按 f32 的精度找，3.14 还是 3.14）
pub fn write_f64(w: io.Writer, v: f64, spec: Spec) !void {
    return write_float_bits(w, v, 64, spec);
}

pub fn write_f32(w: io.Writer, v: f32, spec: Spec) !void {
    return write_float_bits(w, v, 32, spec);
}

// f16 / bf16 / f80 / f128（插值按类型调这个；f32 / f64 也收）。泛型：按值的类型展开，几种少用的浮点一个函数管
pub fn write_float(w: io.Writer, v: $T, spec: Spec) !void {
    var f = wide.f128_format;
    var bits: u128 = 0;
    if (T == f16) {
        if (spec.has_precision) return write_f64(w, v as f64, spec);
        f = wide.f16_format;
        bits = #bit_cast(u16, v);
    } else if (T == bf16) {
        if (spec.has_precision) return write_f64(w, v as f64, spec);
        f = wide.bf16_format;
        bits = #bit_cast(u16, v);
    } else if (T == f80) {
        f = wide.f80_format;
        bits = #bit_cast(u80, v);
    } else if (T == f128) {
        bits = #bit_cast(u128, v);
    } else if (T == f32) {
        return write_f32(w, v, spec);
    } else if (T == f64) {
        return write_f64(w, v, spec);
    } else {
        #compile_error("fmt.write_float takes a float");
    }
    const sign = if (wide.negative(bits, f)) "-" else if (spec.plus) "+" else ""; // -0 也写负号
    switch (wide.classify(bits, f)) {
        .nan => return pad(w, "", "nan", spec, true),
        .inf => return pad(w, sign, "inf", spec, true),
        .zero => {
            if (!spec.has_precision and !spec.exponent) return pad(w, sign, "0", spec, true);
        },
        .finite => {},
    }
    const zero = wide.classify(bits, f) == .zero;
    if (spec.exponent and (spec.has_precision or zero)) {
        var ds: [301]u8 = #splat([301]u8, '0');
        const kept = ds[0 .. #min(spec.precision, 300) as usize + 1];
        return scientific(w, sign, kept, if (zero) 0 else wide.leading(kept, bits, f), spec);
    }
    if (spec.has_precision) {
        var fixed_buf: [wide.fixed_len]u8 = undefined;
        return pad(w, sign, wide.fixed(&fixed_buf, bits, f, #min(spec.precision, 300)), spec, true);
    }
    const d = wide.shortest(bits, f);
    var digits: [40]u8 = undefined; // u128 至多 39 位
    var n: usize = 0;
    var m = d.digits;
    while (m > 0) {
        digits[39 - n] = '0' + #trunc(u8, m % 10);
        m /= 10;
        n += 1;
    }
    if (spec.exponent) return scientific(w, sign, digits[40 - n ..], d.exp + n as i32 - 1, spec);
    var buf: [400]u8 = undefined;
    return pad(w, sign, layout(&buf, digits[40 - n ..], d.exp), spec, true);
}

fn write_float_bits(w: io.Writer, v: f64, bits: u32, spec: Spec) !void {
    if (v != v) return pad(w, "", "nan", spec, true);
    const raw = #bit_cast(u64, v);
    const sign = if ((raw >> 63) != 0) "-" else if (spec.plus) "+" else ""; // -0 也写负号
    if (((raw >> 52) & 0x7ff) == 0x7ff) return pad(w, sign, "inf", spec, true);
    const magnitude = #abs(v);
    if (spec.exponent and (spec.has_precision or v == 0)) {
        var ds: [301]u8 = #splat([301]u8, '0');
        const kept = ds[0 .. #min(spec.precision, 300) as usize + 1];
        return scientific(w, sign, kept, if (v == 0) 0 else wide.leading64(kept, #bit_cast(u64, magnitude)), spec);
    }
    if (spec.exponent) {
        var ds: [20]u8 = undefined;
        const s = shortest_digits(&ds, magnitude, bits);
        return scientific(w, sign, s.digits, s.exp + s.digits.len as i32 - 1, spec);
    }
    if (spec.has_precision) {
        var fixed_buf: [wide.fixed64_len]u8 = undefined;
        return pad(w, sign, wide.fixed64(&fixed_buf, raw, #min(spec.precision, 300)), spec, true);
    }
    var buf: [400]u8 = undefined;
    return pad(w, sign, shortest(&buf, magnitude, bits), spec, true);
}

// 最短的写法排成文字（v 不是负的、有限），同 JavaScript 的 Number.toString：第一位在 10^-7 和 10^21 之间写成小数
// （0.000001、123.45、100000000000000000000），别的写成 1e-7、1.5e+21
fn shortest(buf: *[400]u8, v: f64, bits: u32) []u8 {
    if (v == 0) {
        buf[0] = '0';
        return buf[0..1];
    }
    var ds: [20]u8 = undefined;
    const s = shortest_digits(&ds, v, bits);
    return layout(buf, s.digits, s.exp);
}

// 读回来还是 v 的最少几位有效数字：v = digits × 10^exp（v 不是零）
fn shortest_digits(digits: *[20]u8, v: f64, bits: u32) struct { digits: []const u8, exp: i32 } {
    const d = if (bits == 32) ryu.shortest_f32(v as f32) else ryu.shortest_f64(v);
    return .{ .digits = to_decimal(digits, d.digits), .exp = d.exp };
}

// 科学计数法：ds 的头一位后面是小数点，1.235e-5（指数的写法同 {x} 自己写成科学计数法时的）
fn scientific(w: io.Writer, sign: []const u8, ds: []const u8, power: i32, spec: Spec) !void {
    var line: [320]u8 = undefined;
    return pad(w, sign, spread(&line, ds, power, spec.upper, false), spec, true);
}

// 断言里显示的 f64。保留原诊断的 17 位精度、至少两位的指数和 Windows 的 NaN 分类。
pub fn diagnostic_f64(buf: *[32]u8, v: f64) []const u8 {
    const raw = #bit_cast(u64, v);
    const start: usize = if (raw >> 63 != 0) 1 else 0;
    if (start != 0) buf[0] = '-';
    if ((raw >> 52) & 0x7ff == 0x7ff) {
        const frac = raw & 0xfffffffffffff;
        var label: []const u8 = if (frac == 0) "inf" else "nan";
        if (builtin.os == .windows and frac != 0) {
            if (frac < 0x8000000000000) label = "nan(snan)";
            if (raw == 0xfff8000000000000) label = "nan(ind)";
        }
        const end = put(buf, start, label);
        return buf[0..end];
    }
    const d = wide.significant17(raw);
    var ds: [64]u8 = undefined;
    const number = layout_digits(buf[start..], to_digits(&ds, #trunc(u64, d.digits), .{}), d.exp, true);
    return buf[0 .. start + number.len];
}

// 有效数字 ds × 10^exp 排成文字（见上）
fn layout(buf: *[400]u8, ds: []const u8, exp: i32) []u8 {
    return layout_digits(buf, ds, exp, false);
}

fn layout_digits(buf: []u8, ds: []const u8, exp: i32, comptime diagnostic: bool) []u8 {
    const n = ds.len;
    const point = (n as i32) + exp; // 小数点前有几位（负的是小数点后先有几个 0）
    var at: usize = 0;
    const fixed = if (diagnostic) point > -4 and point <= 17 else point > -6 and point <= 21;
    if (fixed) {
        if (point <= 0) { // 0.000ddd
            at = put(buf, at, "0.");
            for _ in [0 .. (-point) as usize) { at = put(buf, at, "0"); }
            at = put(buf, at, ds);
        } else if (point as usize >= n) { // ddd000
            at = put(buf, at, ds);
            for _ in [0 .. (point as usize) - n) { at = put(buf, at, "0"); }
        } else { // dd.ddd
            at = put(buf, at, ds[0 .. point as usize]);
            at = put(buf, at, ".");
            at = put(buf, at, ds[point as usize ..]);
        }
        return buf[0..at];
    }
    return spread(buf, ds, point - 1, false, diagnostic);
}

// d.ddde±x；two：指数至少两位
fn spread(buf: []u8, ds: []const u8, power: i32, upper: bool, comptime two: bool) []u8 {
    var at = put(buf, 0, ds[0..1]);
    if (ds.len > 1) {
        at = put(buf, at, ".");
        at = put(buf, at, ds[1..]);
    }
    at = put(buf, at, if (upper) "E" else "e");
    at = put(buf, at, if (power < 0) "-" else "+");
    const size = #abs(power) as u64;
    if (two and size < 10) at = put(buf, at, "0");
    var ebuf: [64]u8 = undefined;
    at = put(buf, at, to_digits(&ebuf, size, .{}));
    return buf[0..at];
}

// 数的文字最多几十个字节：不向量化（aarch64 上向量化出 32 字节一轮的主循环，长度的上界第二遍 O2 才看出来、再删掉它，--o2-again 报）
fn put(buf: []u8, at: usize, s: []const u8) usize {
    @vectorize(false)
    for i in [0..s.len) { buf[at + i] = s[i]; }
    return at + s.len;
}

// 无符号的数写进 buf 的末尾（按 spec 的进制），返回写好的那一段（u64、u128 共用；buf 要够最长的二进制）
fn to_digits(buf: []u8, v: $T, spec: Spec) []u8 {
    if (spec.base == 0 or spec.base == 10) return to_decimal(buf, v);
    const base: T = spec.base;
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

// 十进制单走一条：除的是常数（编成乘法），一次出两位。进制当变量除的话一位一次真的除法，写 JSON 时光它就占一成多（2027-01-01）
fn to_decimal(buf: []u8, v: $T) []u8 {
    var i = buf.len;
    var n = v;
    if (comptime #bits(T) > 64) { // u128：十九位一段地拆成 u64 来算
        const chunk: T = 10_000_000_000_000_000_000;
        while (n >= chunk) {
            const low = to_decimal(buf[0..i], #trunc(u64, n % chunk));
            n /= chunk;
            for k in [i - 19 .. i - low.len) { buf[k] = '0'; }
            i -= 19;
        }
        return buf[i - to_decimal(buf[0..i], #trunc(u64, n)).len ..];
    } else {
        while (n >= 100) {
            i -= 2;
            buf[i..][0..2].* = pairs[#trunc(usize, n % 100) * 2 ..][0..2].*;
            n /= 100;
        }
        if (n >= 10) {
            i -= 2;
            buf[i..][0..2].* = pairs[#trunc(usize, n) * 2 ..][0..2].*;
        } else {
            i -= 1;
            buf[i] = '0' + #trunc(u8, n);
        }
        return buf[i..];
    }
}

const pairs = "00010203040506070809101112131415161718192021222324252627282930313233343536373839404142434445464748495051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899";

// 自己写数的类型（math.IntBig 这些）用：正负号 + 数字，照整数的规矩补齐（默认右对齐、{n:08} 的 0 补在正负号后面）
pub fn write_numeric(w: io.Writer, sign: []const u8, body: []const u8, spec: Spec) !void {
    return pad(w, sign, body, spec, true);
}

// 前缀（正负号）+ 正文，按宽度补齐：数默认右对齐、补 0 的补在正负号后面；字符串默认左对齐
fn pad(w: io.Writer, sign: []const u8, body: []const u8, spec: Spec, numeric: bool) !void {
    if (spec.comma and numeric) return pad_grouped(w, sign, body, spec);
    const len = if (spec.width == 0) 0 as usize else sign.len + (if (numeric) body.len else columns(body));
    if (spec.width <= len) {
        if (sign.len == 0) return w.write(body);
        if (sign.len == 1 and body.len < 40) { // 平常的数：拼好一次写，少走一趟接口
            var line: [40]u8 = undefined;
            line[0] = sign[0];
            for *o, c in line[1 .. body.len + 1], body { o.* = c; }
            return w.write(line[0 .. body.len + 1]);
        }
        try w.write(sign);
        return w.write(body);
    }
    const gap = spec.width - len;
    if (numeric and spec.zero and spec.align == 0) {
        if (sign.len > 0) (try w.write(sign));
        try fill(w, '0', gap);
        return w.write(body);
    }
    const fill_char: u32 = if (spec.fill == 0) ' ' else spec.fill;
    const align: u8 = if (spec.align != 0) spec.align else if (numeric) '>' else '<';
    const before: usize = if (align == '<') 0 else if (align == '^') gap / 2 else gap;
    try fill(w, fill_char, before);
    if (sign.len > 0) (try w.write(sign));
    try w.write(body);
    return fill(w, fill_char, gap - before);
}

// 同 pad，小数点前面的数字三位一组隔开（{n:,}、{amount:>12,.2}）；补在前面的 0 不分组
fn pad_grouped(w: io.Writer, sign: []const u8, body: []const u8, spec: Spec) !void {
    var whole: usize = 0; // 小数点前面有几位；inf、nan 是 0
    while (whole < body.len and body[whole] in ['0'..'9']) whole += 1;
    const len = sign.len + body.len + (whole -| 1) / 3;
    const gap = spec.width as usize -| len;
    const zeros = spec.zero and spec.align == 0;
    const fill_char: u32 = if (spec.fill == 0) ' ' else spec.fill;
    const before: usize = if (zeros) 0 else if (spec.align == '<') 0 else if (spec.align == '^') gap / 2 else gap;
    try fill(w, fill_char, before);
    if (sign.len > 0) (try w.write(sign));
    if (zeros) try fill(w, '0', gap);
    var at: usize = 0;
    while (at < whole) {
        const n = (whole - at - 1) % 3 + 1;
        if (at != 0) (try w.write(","));
        try w.write(body[at .. at + n]);
        at += n;
    }
    try w.write(body[whole..]);
    if (!zeros) try fill(w, fill_char, gap - before);
}

// 自己写了 format、不收 spec 的值给了宽度（{sheet.get(c):<14}）：先写一遍只数占几列，再按对齐补空（默认靠左，同文字）。
// format 因此会跑两遍，不用给它分配
pub fn write_padded(w: io.Writer, v: $T, spec: Spec) !void {
    var taken = Taken{};
    try v.format(&taken as io.Writer);
    const gap = spec.width as usize -| taken.columns;
    const fill_char: u32 = if (spec.fill == 0) ' ' else spec.fill;
    const before: usize = if (spec.align == '>') gap else if (spec.align == '^') gap / 2 else 0;
    try fill(w, fill_char, before);
    try v.format(w);
    return fill(w, fill_char, gap - before);
}

// 只数写进来的一共占几列
const Taken = struct {
    columns: usize = 0,

    pub fn write(self: *Taken, s: []const u8) !void {
        self.columns += columns(s);
    }
};

// 在终端里占几列：汉字、全角的两列，叠在前一个字上的不占（照字节数补，中文的表格就对不齐）。全是 ASCII 的不查表
fn columns(s: []const u8) usize {
    for c in s { if (c >= 0x80) return text.width(s); }
    return s.len;
}

fn fill(w: io.Writer, c: u32, n: usize) !void {
    var one: [4]u8 = undefined;
    const size = text.encode(c, &one);
    var chunk: [48]u8 = undefined; // 1、2、3、4 都除得尽
    if (size == 1) { for *x in &chunk { x.* = one[0]; } } else for *x, i in &chunk, [0..) { x.* = one[i % size]; };
    const takes = columns(one[0..size]); // 汉字、全角的占两列：填到放不下为止，剩的一列空着
    var left = if (takes > 1) n / takes else n;
    while (left > 0) {
        const k = #min(left, chunk.len / size);
        try w.write(chunk[0 .. k * size]);
        left -= k;
    }
    if (takes > 1 and n % takes != 0) try w.write(" ");
}

test "Spec.parse：跑起来才知道的格式，和写在插值里的一样；写错的是 null" {
    var buf: [64]u8 = undefined;
    const f: Fn([]const u8) []const u8 = |how| => {
        var w = io.FixedWriter.init(&buf);
        write_float(w.writer(), 1234.5 as f64, Spec.parse(how).!) catch return "";
        return w.written();
    };
    try #expect(f(".2") == "1234.50"
        and f(">9.1") == "   1234.5"
        and f("010.1") == "00001234.5"
        and f("+,.0") == "+1,234");
    try #expect(f("─^11.1") == "──1234.5───" and f("") == "1234.5");
    var w = io.FixedWriter.init(&buf);
    try write_int(w.writer(), 48879, Spec.parse("08X").!);
    try #expect(w.written() == "0000BEEF");
    for bad in [_][]const u8{ ".", "5d", "x5", "??", ".2f", ".00" } { try #expect(Spec.parse(bad) == null); }
}

test "整数写成十进制：位数变的地方、最大最小、128 位的分段" {
    const testing_eq: Fn([]const u8, []const u8) !void = |got, want| => #expect(got == want);
    var buf: [64]u8 = undefined;
    for v, want in [_]u64{
        0, 9, 10, 99, 100, 101, 999, 1000, 12345, 1_000_000, 18_446_744_073_709_551_615
    }, [_][]const u8{
        "0", "9", "10", "99", "100", "101", "999", "1000", "12345", "1000000", "18446744073709551615"
    } { try testing_eq(try buf_print(&buf, $"{v}"), want); }
    try testing_eq(
        try buf_print(
            &buf, $"{-9_223_372_036_854_775_808 as i64} {-1 as i8} {-10 as i32:5}|{-7 as i32:04}|{-1234567 as i32:,}"
        ),
        "-9223372036854775808 -1   -10|-007|-1,234,567"
    );
    try testing_eq(
        try buf_print(&buf, $"{340_282_366_920_938_463_463_374_607_431_768_211_455 as u128}"),
        "340282366920938463463374607431768211455"
    );
    try testing_eq(
        try buf_print(&buf, $"{10_000_000_000_000_000_000_000 as u128} {20_000_000_000_000_000_001 as u128}"),
        "10000000000000000000000 20000000000000000001"
    );
    var p: u128 = 1;
    for k in [0..38) { // 10 的各次方、少一的
        const s = try buf_print(&buf, $"{p}");
        try #expect(s.len == k + 1 and s[0] == '1' and s[1..].all(|c| => c == '0'));
        const t = try buf_print(&buf, $"{p - 1}");
        try #expect(k == 0 or t.len == k and t.all(|c| => c == '9'));
        p *= 10;
    }
}
