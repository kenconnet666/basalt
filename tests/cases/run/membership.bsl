// 覆盖求值顺序、区间短路、命名容器、内建切片方法和上下文关键字。
// #release
// #output: ok
// #output: byte true false true
// #output: writable true false
// #output: tuple true false true true
import std.io;

const pictures = .{ "jpg", "png" };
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

const Kind = enum { red, green, blue };
const Shape = union(enum) { circle: f32, square: f32, none };

fn small(T: type) bool {
    return T in .{ u8, i8 };
}

// 在列出的几个值里：按左边的类型查，左边只算一次，后面的不一定算
fn listed(k: Kind, s: *const Shape) void {
    if (k not in .{ .red, .blue } or k in .{ .green } or k in .{}) #panic("enum list");
    if (s.* in .{ .circle, .none } or s.* not in .{ .square, .none }) #panic("union list");
    calls = 0;
    value = 5;
    if (mark(1, 7) not in .{ mark(2, 3), mark(3, 7), mark(4, 9) } or calls != 123) #panic("list order");
    const word: []const u8 = "two";
    if (word not in .{ "one", "two" } or word in .{ "tw", "three" }) #panic("text list");
    if (comptime !small(u8) or small(u16)) #panic("type list");
    const maybe: ?u8 = 3;
    if (maybe not in .{ null, 3 } or maybe in .{ null, 4 }) #panic("optional list");
}

pub fn main() void {
    listed(.blue, &.{ .square = 2 });
    calls = 0;
    value = 5;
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

    // 左边是一个字节：查有没有这一个；左边是一段：查子串
    const word: []const u8 = "bob";
    const b: u8 = 'o';
    io.println($"byte {b in word} {'x' as u8 in word} {"ob" in word}");

    // 左边是可写的 []u8（刚拼出来的）：照只读的比
    var letters = [_]u8{ 'p', 'n', 'g' };
    const ext: []u8 = &letters;
    io.println($"writable {ext in .{ "jpg", "png" }} {ext not in .{ "gif", "png" }}");

    // 右边是存着的一组（元组）：同直接列出来
    const both = .{ x + 1, x };
    io.println($"tuple {ext in pictures} {"txt" in pictures} {"gif" not in pictures} {x in both}");
}
