// 回调写返回类型的几种写法（TypeScript、Rust、C++ 能写，这里不写）；调了类型内部用的方法，而公开的那个登记过也叫这个
// #not: wasm32（wasm32-wasip1 没有线程）
import std.io;
import std.core.mem;

fn run(f: Fn() !void) void { f() catch |e| io.println($"{e}"); }
fn twice(f: Fn(i32) i32) i32 { return f(f(1)); }

pub fn main() void {
    run(|| => !void { return error.oops; }); // #error(P001): a lambda's result type isn't written
    run(|| !void => { return error.oops; }); // #error(P001): a lambda's result type isn't written
    _ = twice(|x| i32 { return x * 2; }); // #error(P001): a lambda's result type isn't written
    _ = twice(|x: i32| -> i32 { return x * 2; }); // #error(P001): a lambda's result type isn't written
    const a = mem.c_allocator();
    var q = io.Queue(u32).init(a, 4);
    defer q.deinit(a);
    _ = q.take(io.blocking()); // #error(S017): what you call from here is 'get'
    _ = mem.dupe_z(a, "x"); // #error(S012): for C: 'c.dupe_z(a, s)' (import std.core.c)
}
