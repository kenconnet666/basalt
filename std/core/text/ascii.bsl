//*
ASCII 的字节分类和大小写 text.ascii（std.md 第 5 节；2026-12-13 从编译器和 std 里各处自己写的小函数收拢来的，照 Zig 的 std.ascii）：
只看 ASCII——别的字节（UTF-8 的多字节字符也是）不是字母、数字、空白，大小写原样。按 Unicode 的分类、大小写在 std.core.text；
整个字符串换大小写是字符串的方法 s.to_upper_ascii(a) / s.to_lower_ascii(a)（std.core.str）。

    if (ascii.is_digit(c)) …
    const up = ascii.to_upper(c);
    const v = ascii.hex_value(c) orelse return error.syntax;
    if (ascii.eql_ignore_case(scheme, "https")) …
*//

pub fn is_digit(c: u8) bool {
    return c >= '0' and c <= '9';
}

pub fn is_hex(c: u8) bool {
    return hex_value(c) != null;
}

pub fn is_upper(c: u8) bool {
    return c >= 'A' and c <= 'Z';
}

pub fn is_lower(c: u8) bool {
    return c >= 'a' and c <= 'z';
}

pub fn is_alpha(c: u8) bool {
    return is_upper(c) or is_lower(c);
}

pub fn is_alnum(c: u8) bool {
    return is_alpha(c) or is_digit(c);
}

// 名字里的字节：字母、数字、_（C 和 basalt 的标识符、正则的 \w）
pub fn is_ident(c: u8) bool {
    return is_alnum(c) or c == '_';
}

// 空格、\t、\n、\v、\f、\r
pub fn is_space(c: u8) bool {
    return c == ' ' or (c >= '\t' and c <= '\r');
}

pub fn to_upper(c: u8) u8 {
    return if (is_lower(c)) c - 32 else c;
}

pub fn to_lower(c: u8) u8 {
    return if (is_upper(c)) c + 32 else c;
}

// 十六进制的一位的值（0～9、a～f、A～F）；别的是 null
pub fn hex_value(c: u8) ?u8 {
    if (is_digit(c)) return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

// 不分 ASCII 大小写地比（HTTP 的头、URL 的协议名这类）
pub fn eql_ignore_case(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for x, i in a, [0..) {
        if (to_lower(x) != to_lower(b[i])) return false;
    }
    return true;
}

test "text.ascii：分类、大小写、十六进制" {
    #expect(is_digit('7') and !is_digit('a') and is_hex('F') and !is_hex('g')) catch |err| return err;
    #expect(is_alpha('q') and !is_alpha('_') and is_ident('_') and !is_ident('-') and !is_alnum(0xE4)) catch |err| return err;
    #expect(is_space('\t') and is_space('\r') and !is_space(0xA0)) catch |err| return err;
    #expect(to_upper('a') == 'A' and to_lower('Z') == 'z' and to_upper('1') == '1' and to_lower(0xC4) == 0xC4) catch |err| return err;
    #expect(hex_value('b').? == 11 and hex_value('9').? == 9 and hex_value('x') == null) catch |err| return err;
    #expect(eql_ignore_case("Content-Length", "content-length") and !eql_ignore_case("abc", "abd") and !eql_ignore_case("a", "ab")) catch |err| return err;
}
