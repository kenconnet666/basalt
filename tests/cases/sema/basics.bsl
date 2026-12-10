// 第一批的检查：名字和 import、结构体和方法、赋值、控制流、调用
import std.io;
import std.fs; // #error(S004): can't resolve import 'std.fs'

const P = struct {
    x: i32,
    y: i32 = 0,
    pub fn get(self: P) i32 => self.x;
    pub fn set(self: *P, v: i32) void { self.x = v; }
};

const Loop = struct { next: Loop }; // #error(S015): contains itself by value
const List = struct { next: ?*List }; // #error(S005): optionals

fn twice() void {}
fn twice() void {} // #error(S003): declared twice

fn missing(a: i32) i32 {
    if (a > 0) return 1;
} // #error(S014): reaches the end without 'return'

fn ok_paths(a: i32) i32 {
    if (a > 0) return 1 else return 2;
}

fn names(p: P, xs: []const i32) void {
    _ = nope; // #error(S001): unknown name 'nope'
    _ = p.z; // #error(S012): has no field 'z'
    _ = p.get(); 
    const q = P{ .x = 1 };
    q.set(2); // #error(S009): changes self
    var r = P{ .y = 1 }; // #error(S002): missing field 'x'
    r.set(1);
    _ = P{ .x = 1, .x = 2 }; // #error(S003): initialized twice
    p.x = 3; // #error(S009): can't assign
    break; // #error(S013): 'break' outside a loop
    io.println(1); // #error(S002): takes a string
    io.flush(); // #error(S012): std.io has no 'flush'
    names(p, xs, xs); // #error(S010): takes 2 arguments, got 3
    a + 1; // #error(S001): unknown name 'a'
    p.get(); // #error(S002): is not used
    for (xs, xs) |x| { _ = x; } // #error(S010): 2 sequences but 1 capture
    for (xs, 0..) |x, i| {
        _ = x;
        _ = i;
    }
    xs[0] = 1; // #error(S009): can't assign through a constant
    defer {
        return; // #error(S013): 'return' can't leave a defer block
    }
}

pub fn main() void {
    const xs: [2]i32 = .{ 1, 2 };
    names(.{ .x = 1 }, &xs);
    _ = ok_paths(1) + missing(1);
}
