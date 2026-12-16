// 错误的其余写法（syntax.md 第 10 节）：errdefer |e|、不知道是不是错误的 return 也跑 errdefer、defer 和 errdefer 的先后、
// 放在内存里的 E!T（结构体、切片）和成对的 E!i64、catch return / unreachable、错误集的子集、在任何错误上 switch、if … else |e| 当值
// #output: undo empty
// #output: order: work d2 e1 d1
// #output: pass-through undo too_long
// #output: point 3 4
// #output: name abc 3
// #output: big 9000000000
// #output: code 7 -1
// #output: kinds known other
// #output: value 3 -2
// #release
import std.io;

const ParseError = error{ empty, too_long };
const IoError = error{closed};
const Point = struct { x: i32, y: i32 };

fn check_len(s: []const u8) ParseError!usize {
    if (s.len == 0) return error.empty;
    if (s.len > 3) return error.too_long;
    return s.len;
}

fn with_undo(s: []const u8) anyerror!usize {
    errdefer |e| {
        io.print("undo ");
        if (e == error.empty) io.println("empty") else io.println("too_long");
    }
    return check_len(s) catch |err| return err;
}

fn order() anyerror!void {
    defer io.println(" d1");
    errdefer io.print(" e1");
    defer io.print(" d2");
    io.print("order: work");
    return error.closed;
}

fn pass_through(s: []const u8) ParseError!usize {
    errdefer io.print("pass-through undo ");
    return check_len(s);
}

fn point(ok: bool) ParseError!Point {
    if (!ok) return error.empty;
    return Point{ .x = 3, .y = 4 };
}

fn name(ok: bool) anyerror!([]const u8) {
    if (!ok) return error.closed;
    return "abc";
}

fn big(ok: bool) IoError!i64 {
    if (!ok) return error.closed;
    return 9000000000;
}

fn code(s: []const u8) i32 {
    const n = check_len(s) catch return -1;
    return n as i32;
}

fn kind(e: anyerror) []const u8 {
    return switch (e) {
        error.empty, error.too_long => "known",
        else => "other",
    };
}

pub fn main() void {
    _ = with_undo("") catch 0;
    order() catch {};
    if (pass_through("long one")) |_| {} else |e| {
        if (e == error.too_long) io.println("too_long");
    }
    const p = point(true) catch unreachable;
    io.println($"point {p.x} {p.y}");
    const s = name(true) catch "?";
    io.println($"name {s} {s.len}");
    io.println($"big {big(true) catch 0}");
    io.println($"code {code("abcdefg"[0..1]) + 6} {code("")}");
    io.println($"kinds {kind(error.empty)} {kind(error.closed)}");
    const v = if (check_len("hello")) |n| n as i32 else |e| if (e == error.too_long) -2 else -3;
    io.println($"value {check_len("hello"[0..3]) catch 0 + 2} {v}");
}
