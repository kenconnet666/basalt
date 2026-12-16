// 错误（syntax.md 第 10 节）：错误集、E!T、anyerror!void、try、catch（含 |e|）、if / else |e|、errdefer 只在出错时跑、error 比较；
// main 返回了错误：打出错误名和错误返回追踪（第 10.2 节），退出码 1
// #exit: 1
// #output: parse 42 = 42
// #output: total = 42
// #output: caught bad_digit
// #output: rollback
// #output: ok path
// #output: error.bad_digit
// #output: errors.bsl:21  parse
// #output: errors.bsl:28  total
// #output: errors.bsl:59  main
import std.io;

const ParseError = error{ empty, bad_digit };

fn parse(s: []const u8) ParseError!u32 {
    if (s.len == 0) return error.empty;
    var n: u32 = 0;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return error.bad_digit;
        n = n * 10 + (ch - '0');
    }
    return n;
}

fn total(a: []const u8, b: []const u8) anyerror!u32 {
    const x = parse(a) catch |err| return err;
    const y = parse(b) catch 0;
    return x + y;
}

fn step(fail: bool) anyerror!void {
    errdefer io.println("rollback");
    defer io.print("");
    if (fail) return error.empty;
    io.println("ok path");
}

pub fn main() anyerror!void {
    io.print("parse 42 = ");
    io.print($"{parse("42") catch |err| return err}");
    io.println("");
    io.print("total = ");
    io.print($"{total("42", "x") catch |err| return err}");
    io.println("");
    if (parse("4x")) |v| {
        io.print($"{v}");
    } else |e| {
        if (e == error.bad_digit) io.println("caught bad_digit");
    }
    const r = parse("") catch |e| switch (e) {
        error.empty => 7,
        error.bad_digit => 8,
    };
    if (r != 7) io.println("wrong catch");
    step(true) catch {};
    step(false) catch |err| return err;
    _ = total("1x", "2") catch |err| return err;
}
