// 编译期跑的函数里：带捕获的小 lambda、走向量的字符串方法、数组长度里调函数再加一
// #output: 21 8 76 found far away
// #output: 3 alpha 48 omega
// #output: 2
import std.io;

const Found = struct { words: usize = 0, longest: usize = 0, at: usize = 0, what: []const u8 = "" };

fn look(comptime text: []const u8) Found {
    var out = Found{};
    const seen = |n: usize| => {
        out.words += 1;
        out.longest = #max(out.longest, n);
    };
    const wrong = |at: usize, what: []const u8| => { out.at = at; out.what = what; };
    for w in text.trim().split(" ") { seen(w.len); }
    if (text.index_of("second line that is far behind")) |i| wrong(i, "found far away");
    return out;
}

fn commas(s: []const u8) usize {
    var n: usize = 0;
    var rest = s;
    while (rest.index_of_byte(',')) |i| {
        n += 1;
        rest = rest[i + 1 ..];
    }
    return n;
}

fn cut(comptime s: []const u8) [commas(s) + 1][]const u8 {
    var out = #splat([commas(s) + 1][]const u8, "");
    var k: usize = 0;
    var rest = s;
    while (rest.index_of_byte(',')) |i| {
        out[k] = rest[0..i];
        rest = rest[i + 1 ..];
        k += 1;
    }
    out[k] = rest;
    return out;
}

pub fn main() void {
    const f = comptime look("  one three fourteen and then goes on for a while, more than a vector wide, second line that is far behind ");
    io.print($"{f.words} {f.longest} {f.at} {f.what}\n");
    const parts = comptime cut("alpha,a much longer piece than thirty two bytes in all,omega");
    io.print($"{parts.len} {parts[0]} {parts[1].len} {parts[2]}\n");
    io.print($"{cut("x,y").len}\n");
}
