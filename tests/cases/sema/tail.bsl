// return #tail f(x) 的编译期检查（syntax.md 第 11 节）：直接调 basalt 的函数、签名和调用方一样、不按地址传；
// #prefetch 收指针和 .{ .rw, .locality }
import std.io;
import std.core.co;

async fn single() co.Gen(u32) {
    yield 1;
}

fn in_loop(n: u32) u32 {
    for (single()) |v| {
        if (n >= v) return #tail in_loop(n - v); // #error(S011): can't bypass iterator cleanup
    }
    return n;
}

async fn in_task(n: u32) co.Task(u32) {
    return #tail in_task(n); // #error(S011): can't bypass coroutine completion
}

const P = struct { x: i32, y: i32 };

fn a(x: u32) u32 {
    return #tail b(x as u64); // #error(S011): needs the callee to take and return the same types
}

fn b(x: u64) u32 {
    return x as u32;
}

fn s(p: P) i32 {
    return #tail s(p); // #error(S011): it goes by address into the caller's frame
}

fn bytes_len(bytes: []const u8) u32 {
    return bytes.len as u32;
}

const by_slice: *fn ([]const u8) u32 = bytes_len;

fn via_ptr_slice(bytes: []const u8) u32 {
    return #tail by_slice(bytes); // #error(S011): through a '*fn' can only pass scalars
}

fn flip(on: bool) bool {
    return !on;
}

const by_bool: *fn (bool) bool = flip;

fn via_ptr_bool(on: bool) bool {
    return #tail by_bool(on); // #error(S011): through a '*fn' can only pass scalars
}

fn ok(n: u32) u32 {
    io.print("");
    if (n == 0) return 0;
    return #tail ok(n - 1);
}

fn w(f: Fn(u32) u32, x: u32) u32 {
    return #tail f(x); // #error(S011): can't go through an 'Fn' value
}

fn lit() u32 {
    return #tail 5; // #error(S010): '#tail' takes a call
}

fn pf(x: u32) void {
    #prefetch(x); // #error(S002): '#prefetch' takes a pointer
    #prefetch(&x, .{ .locality = 7 }); // #error(S010): options are
    #prefetch(&x, .{ .rw = .write });
}
