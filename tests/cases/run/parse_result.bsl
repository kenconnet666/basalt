// 普通枚举只在返回类型里标成错误，成员由返回签名确定。
// #output: ok empty bad_digit overflow
// #release
import std.io;

const ParseError = enum { empty, bad_digit, overflow };

fn parse(text: []const u8) u32 | !ParseError {
    if text.len == 0 {
        return error.empty;
    }
    var value: u32 = 0;
    for c in text {
        if c not in ['0'..'9'] {
            return error.bad_digit;
        }
        const next = #checked_mul(value, 10) orelse return error.overflow;
        value = #checked_add(next, c - '0') orelse return error.overflow;
    }
    return value;
}

fn describe(text: []const u8) []const u8 {
    return switch parse(text) {
        u32 => "ok",
        !ParseError err => #error_name(err),
    };
}

pub fn main() void {
    const limit = parse("4294967295");
    if limit is !ParseError {
        #panic("unexpected parse error");
    }
    if limit != 4294967295 or ParseError.empty == ParseError.bad_digit {
        #panic("wrong numeric result");
    }
    io.println($"{describe("123")} {describe("")} {describe("1x")} {describe("4294967296")}");
}
