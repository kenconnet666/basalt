//! 解析数（docs/std.md 第 5 节）：parse_int 自己写；parse_f64 现在借 C 的 strtod（运行时的 bs_parse_f64 先按写法查），
//! 第五批换成自己按 Eisel-Lemire 写的（fast_float 的算法）。不看区域设置，小数点永远是 .。

extern fn bs_parse_f64(s: [*]const u8, len: usize, out: *f64) bool;

/// invalid_number：不是这个写法；overflow：装不下
pub const ParseError = error{ invalid_number, overflow };

/// 整数：[+-]数字，base 是 2..36（字母大小写都行），可以有 _ 分隔（不在开头、结尾，不连着）；无符号的数只认 -0
pub fn parse_int(T: type, s: []const u8, base: u8) ParseError!T {
    if (base < 2 or base > 36 or s.len == 0) return error.invalid_number;
    const negative = s[0] == '-';
    const digits = if (s[0] == '-' or s[0] == '+') s[1..] else s;
    if (digits.len == 0 or digits[0] == '_' or digits[digits.len - 1] == '_') return error.invalid_number;
    const unsigned = ~(0 as T) > 0;
    var v: T = 0;
    var prev_sep = false;
    for (digits) |c| {
        if (c == '_') {
            if (prev_sep) return error.invalid_number;
            prev_sep = true;
            continue;
        }
        prev_sep = false;
        const d: u8 = if (c >= '0' and c <= '9') c - '0' else if (c >= 'a' and c <= 'z') c - 'a' + 10 else if (c >= 'A' and c <= 'Z') c - 'A' + 10 else 36;
        if (d >= base or (negative and unsigned and d != 0)) return error.invalid_number;
        // 负数往下累加：最小值（-128）也装得下
        v = #checked_mul(v, base as T) orelse return error.overflow;
        v = (if (negative) #checked_sub(v, d as T) else #checked_add(v, d as T)) orelse return error.overflow;
    }
    return v;
}

/// 浮点：[+-]数字[.数字][e[+-]数字]、inf、nan；太大是 ±inf、太小是 0（同 Rust）
pub fn parse_f64(s: []const u8) ParseError!f64 {
    var v: f64 = 0;
    if (!bs_parse_f64(s.ptr, s.len, &v)) return error.invalid_number;
    return v;
}

pub fn parse_f32(s: []const u8) ParseError!f32 {
    return (try parse_f64(s)) as f32;
}
