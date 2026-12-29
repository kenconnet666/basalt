// #output: 3 7 -1
// #output: 1500 60
// comptime f() catch |e| …：先算出 f()，成功就是常量、失败时 e 是哪个错误编译期就知道；体是 return comptime … 的，调用处就是常量
import std.io;

const Span = struct { ms: u32 };

fn parse(text: []const u8) !Span {
    var n: u32 = 0;
    for c, i in text, [0..) {
        if (c >= '0' and c <= '9') { n = n * 10 + (c - '0'); continue; }
        if (text[i..] == "s") return .{ .ms = n * 1000 };
        if (text[i..] == "ms") return .{ .ms = n };
        return error.bad_unit;
    }
    return error.no_unit;
}

// 写错了是编译错误，话里带着是哪个错误
fn span(comptime text: []const u8) Span {
    return comptime parse(text) catch |e| #compile_error($"'{text}' isn't a time span: {e}");
}

const table = [_]Span{ span("1500ms"), span("60ms") }; // 全局的初值里能直接调

fn digits(comptime text: []const u8) i32 {
    const n = comptime count(text) catch return -1;
    return n;
}

fn count(text: []const u8) !i32 {
    for c in text { if (c < '0' or c > '9') return error.not_a_digit; }
    return text.len as i32;
}

pub fn main() void {
    io.println($"{digits("123")} {digits("1234567")} {digits("12x")}");
    io.println($"{table[0].ms} {table[1].ms}");
}
