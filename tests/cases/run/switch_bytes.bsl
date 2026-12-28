// switch 分得了能改的文字（[]u8），不只 []const u8：定长数组切一下就行
// #output: unique
// #output: other
// #output: hi
import std.io;

fn kind(code: [5]u8) []const u8 {
    var c = code;
    return switch (c[0..]) {
        "23505" => "unique",
        "23503", "23502" => "missing",
        else => "other",
    };
}

pub fn main() void {
    io.println(kind("23505".*));
    io.println(kind("00000".*));
    var buf: [8]u8 = undefined;
    buf[0] = 'h';
    buf[1] = 'i';
    const word: []u8 = buf[0..2];
    switch (word) {
        "hi" => io.println(word),
        else => io.println("?"),
    }
}
