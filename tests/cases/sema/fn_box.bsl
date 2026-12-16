// #fn_box 的编译期检查（syntax.md 第 13.3 节）：要 mem.Allocator，跟 std 接成包
import std.core.mem;

fn boxes(a: mem.Allocator) anyerror!void {
    const k: i32 = 2;
    const j: i32 = 3;
    const f: Fn(i32) i32 = #fn_box(a, [k] |x| => x + j) catch |err| return err; // #error(S002): #fn_box keeps only the values it lists; add 'j'
    const g: Fn(i32) i32 = #fn_box(a, |x| => x) catch |err| return err; // #error(S010): #fn_box takes an allocator and a lambda with the values it keeps
    const h: Fn(i32) i32 = #fn_box(k, [] |x| => x) catch |err| return err; // #error(S002): #fn_box needs a mem.Allocator first
    _ = #fn_box(a, [k] |x| => x) catch |err| return err; // #error(S006): #fn_box needs to know its function type here
    _ = f;
    _ = g;
    _ = h;
}
