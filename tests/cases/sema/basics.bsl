// 第一批的检查：名字和 import、结构体和方法、赋值、控制流、调用
import std.io;
import std.core.fs; // #error(S012): has no 'fs'
import std.no_such_pkg; // #error(S004): unknown standard package 'std.no_such_pkg': not a package of the toolchain's std

const P = struct {
    x: i32,
    y: i32 = 0,
    pub fn get(self: P) i32 { return self.x; }
    pub fn set(self: *P, v: i32) void { self.x = v; }
};

const Loop = struct { next: Loop }; // #error(S015): contains itself by value
const MaybeSelf = struct { again: ?MaybeSelf }; // #error(S015): contains itself by value
const RingA = struct { b: ?RingB = null }; // #error(S015): contains itself by value
const RingB = struct { c: RingC = .{} };
const RingC = struct { a: ?RingA = null };
const List = struct { next: ?*List }; // 经可选的指针指回自己可以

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
    p.x = 3; // #error(S009): 'p' is a parameter and can't be changed: copy it into a 'var', or take a '*T' to change the caller's value
    q.x = 3; // #error(S009): 'q' is declared 'const': declare it with 'var' to change it
    break; // #error(S013): 'break' outside a loop
    io.println(1); // #error(S002): takes a string
    io.flush(); // #error(S012): module 'io' has no 'flush'
    names(p, xs, xs); // #error(S010): takes 2 arguments, got 3
    a + 1; // #error(S001): unknown name 'a'
    p.get(); // #error(S101): is not used
    for x in xs, xs { _ = x; } // #error(S010): 2 sequences but 1 capture
    for x, i in xs, [0..) {
        _ = x;
        _ = i;
    }
    xs[0] = 1; // #error(S009): can't assign through a constant
}

// 以 0 结尾的指针 / 切片：去掉结束符不用写 as，加上要写（自己保证）
fn zero_ends(p: [*]const u8, s: []const u8, z: [:0]const u8) void {
    const a: [*:0]const u8 = p; // #error(S002): expected [*:0]const u8, found [*]const u8
    const b: [:0]const u8 = s; // #error(S002): expected [:0]const u8, found []const u8
    const c: [*:0]const u8 = p as [*:0]const u8;
    const d: []const u8 = z;
    const e: [*]const u8 = z.ptr;
    const f: [:0]u8 = z; // #error(S002): expected [:0]u8, found [:0]const u8
    _ = a;
    _ = b;
    _ = c;
    _ = d;
    _ = e;
    _ = f;
}

pub fn main() void {
    const xs: [2]i32 = .{ 1, 2 };
    names(.{ .x = 1 }, &xs);
    _ = ok_paths(1) + missing(1);
    zero_ends("a", "b", "c");
}

// 函数以外的 return（敲到一半的全局初值）：报错，不崩（LSP 里崩过）
const maybe: ?i32 = 3;
const outside = maybe ?? return; // #error(S013): only allowed inside a function
