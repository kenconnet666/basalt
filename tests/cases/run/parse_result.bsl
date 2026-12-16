// 普通枚举只在返回签名中标记为错误，由当前签名解析成员。
// #output: ok empty bad_digit overflow
// #release
import std.io;

const ParseError = enum { empty, bad_digit, overflow };

fn parse(text: []const u8) u32 | !ParseError {
    if (text.len == 0) {
        return error.empty;
    }
    var value: u32 = 0;
    for c in text {
        if (c not in ['0'..'9']) {
            return error.bad_digit;
        }
        const digit: u32 = c - '0';
        if (value > (4294967295 - digit) / 10) {
            return error.overflow;
        }
        value = value * 10 + digit;
    }
    return value;
}

fn describe(text: []const u8) []const u8 {
    return switch (parse(text)) {
        u32 => "ok",
        !ParseError err => #error_name(err),
    };
}

pub fn main() void {
    const limit = parse("4294967295");
    if (limit is !ParseError) {
        #panic("unexpected parse error");
    }
    if (limit != 4294967295 or ParseError.empty == ParseError.bad_digit) {
        #panic("wrong numeric result");
    }
    io.println($"{describe("123")} {describe("")} {describe("1x")} {describe("4294967296")}");
}
