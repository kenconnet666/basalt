// 成功值和错误枚举都是普通联合成员，返回时明确写出枚举名。
// #output: ok empty bad_digit overflow
// #release
import std.io;

const ParseError = enum { empty, bad_digit, overflow };

fn parse(text: []const u8) u32 | ParseError {
    if text.len == 0 {
        return ParseError.empty;
    }
    var value: u32 = 0;
    for c in text {
        if c not in ['0'..'9'] {
            return ParseError.bad_digit;
        }
        const digit: u32 = c - '0';
        if value > (4294967295 - digit) / 10 {
            return ParseError.overflow;
        }
        value = value * 10 + digit;
    }
    return value;
}

fn describe(text: []const u8) []const u8 {
    return switch parse(text) {
        u32 => "ok",
        ParseError err => #tag_name(err),
    };
}

pub fn main() void {
    const limit = parse("4294967295");
    if limit is ParseError {
        #panic("unexpected parse error");
    }
    if limit != 4294967295 or ParseError.empty == ParseError.bad_digit {
        #panic("wrong numeric result");
    }
    io.println($"{describe("123")} {describe("")} {describe("1x")} {describe("4294967296")}");
}
