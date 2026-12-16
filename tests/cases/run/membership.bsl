// 覆盖求值顺序、区间短路、命名容器、内建切片方法和上下文关键字。
// #release
// #output: ok
import std.io;

var value: i32 = 5;
var calls: i32 = 0;

fn mark(n: i32, answer: i32) i32 {
    calls = calls * 10 + n;
    value = 20;
    return answer;
}

const Set = struct {
    pub fn contains(self: Set, x: i32) bool {
        _ = self;
        return x == 5;
    }
};

fn changed() Set {
    _ = mark(2, 0);
    return .{};
}

fn update(x: *i32) i32 {
    x.* = 20;
    return 0;
}

fn outside(x: i32) bool {
    return x not in [2..5];
}

pub fn main() void {
    const not: i32 = 2;
    const in: i32 = 5;
    if (not not in [not..in) or in in [not..in) or in not in [not..in]) #panic("contextual names");
    if (comptime outside(5) or !outside(6)) #panic("inclusive end");
    if (value not in [mark(1, 0)..mark(2, 10)) or calls != 12) #panic("range order");
    var local: i32 = 5;
    if (!(local in [update(&local)..10)) or local != 20) #panic("local snapshot");
    calls = 0;
    if (mark(1, 3) in [mark(2, 4)..mark(3, 5)) or calls != 12) #panic("short circuit");
    value = 5;
    calls = 0;
    if (value not in changed() or calls != 2) #panic("container snapshot");
    calls = 0;
    if (mark(1, 9) in changed() or calls != 12) #panic("container order");
    const xs = [_]u32{ 3, 4, 8 };
    const slice: []const u32 = &xs;
    const x: u32 = 4;
    if (x not in slice or 42 in slice or x not in xs or 5 in &xs) #panic("generic slice");
    if (!(x in slice and 42 not in (slice) and 8 in xs)) #panic("precedence");
    const text: []const u8 = "abc123";
    if ("bc" not in text or "ac" in text or "" not in text) #panic("substring");
    if (x ∉ slice or 8 ∉ xs or "bc" ∉ text or "z" ∈ text) #panic("symbol membership");
    calls = 0;
    value = 5;
    if (value ∉ changed() or calls != 2) #panic("symbol order");
    io.println("ok");
}
