// @discardable：返回值可以不接。错误、要 deinit 的照旧管；没有返回值的写它是错的
import std.core.mem;
import std.core.collections.{List};

@discardable fn put(x: *i32, v: i32) i32 {
    const old = x.*;
    x.* = v;
    return old;
}
fn plain(x: i32) i32 { return x; }
@discardable fn risky(x: i32) !i32 {
    if (x > 1) return error.big;
    return x;
}
@discardable fn made(a: mem.Allocator) List(i32) { return List(i32).init(a); }
@discardable fn nothing() void {} // #error(S025): '@discardable' says the result may be left unused, but 'nothing' returns nothing

pub fn main() void {
    var n: i32 = 1;
    put(&n, 2);
    plain(n); // #error(S101): the return value of 'plain' (i32) is not used; write '_ = …' to discard it
    risky(n); // #error(S002): the error of this call is ignored: handle it with 'catch' or 'if ... else |err|'
    made(mem.c_allocator()); // #error(S113): 'made' returns a List(i32), which has a 'deinit'; ignoring it leaks it: bind it with 'var' and call 'deinit' when done
    nothing();
}
