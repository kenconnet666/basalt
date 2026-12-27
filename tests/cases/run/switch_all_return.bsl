// 每个分支自己返回的 switch 后面不用再写 return：带条件（where）的、按文字比的、几个值一起比的，以前说“没返回”（S014）——
// 它们展开成一串 if，每支末尾都补了一个跳出
// #output: 1 3 2 0
// #output: 10 20 -1
// #output: 3 2 1
import std.io;

const Token = union(enum) { number: f64, op: u8, end };

fn token(t: Token) i32 {
    switch (t) {
        .op => |c| where (c == '+') { return 1; },
        .op => return 3,
        .number => return 2,
        .end => return 0,
    }
}

fn word(s: []const u8) i32 {
    switch (s) {
        "ten" => return 10,
        "twenty" => { return 20; },
        else => return -1,
    }
}

fn both(a: bool, b: bool) i32 {
    switch (.{ a, b }) {
        .{ true, true } => return 3,
        .{ true, false } => return 2,
        else => return 1,
    }
}

pub fn main() void {
    io.println($"{token(.{ .op = '+' })} {token(.{ .op = '-' })} {token(.{ .number = 1 })} {token(.end)}");
    io.println($"{word("ten")} {word("twenty")} {word("x")}");
    io.println($"{both(true, true)} {both(true, false)} {both(false, true)}");
}
