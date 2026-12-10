// lambda 和函数类型的编译期检查（syntax.md 第 13 节）
// #batch: 4
fn apply(f: Fn(i32) i32, x: i32) i32 {
    return f(x);
}

fn apply_ptr(f: *fn (i32) i32, x: i32) i32 {
    return f(x);
}

fn twice(f: Fn(Fn(i32) i32) i32) i32 {
    return f(|v| v);
}

fn bare(f: fn (i32) i32) void { // #error(S018): a function type is written '*fn (…) R'
    _ = f;
}

const global_f: Fn(i32) i32 = |x| x; // #error(S005): a lambda goes inside a function

import std.mem;

fn boxes(a: mem.Allocator) !void {
    const k: i32 = 2;
    const j: i32 = 3;
    const f: Fn(i32) i32 = try #fn_box(a, [k] |x| x + j); // #error(S002): #fn_box keeps only the values it lists; add 'j'
    const g: Fn(i32) i32 = try #fn_box(a, |x| x); // #error(S010): #fn_box takes an allocator and a lambda with the values it keeps
    const h: Fn(i32) i32 = try #fn_box(k, [] |x| x); // #error(S002): #fn_box needs a mem.Allocator first
    _ = try #fn_box(a, [k] |x| x); // #error(S006): #fn_box needs to know its function type here
    _ = f;
    _ = g;
    _ = h;
}

fn uses() void {
    const k: i32 = 2;
    const loose = |x| x; // #error(S006): a lambda needs to know its function type here
    _ = apply_ptr(|x| x * k, 1); // #error(S002): it can't use 'k'
    _ = apply(|x, y| x + y, 1); // #error(S010): this lambda takes 2 parameters, but here it must take 1
    _ = apply(|x: u8| x, 1); // #error(S002): this parameter is i32 here, not u8
    const p: *fn (i32) i32 = undefined;
    _ = apply(p, 1); // #error(S002): expected Fn(i32) i32, found *fn (i32) i32
    _ = twice(|g| g(k)); // 抓外层的 k：行
    _ = twice(|g| apply(|v| v + k, g(1))); // lambda 里的 lambda 抓最外层的 k：行
    _ = loose;
}

// 带捕获的 lambda 返回出去、存到这一帧外面（上下文在栈上）：要 #fn_box
const Button = struct { on_click: Fn(i32) i32 = undefined };

var saved: ?Fn(i32) i32 = null;

fn escapes(b: *Button, k: i32) Fn(i32) i32 {
    b.on_click = |x| x * k; // #error(S002): so it can't be stored outside this function's frame
    saved = |x| x - k; // #error(S002): so it can't be stored outside this function's frame
    var local = Button{};
    local.on_click = |x| x + k; // 这一帧里的：行
    _ = local.on_click(1);
    b.on_click = |x| x + 1; // 没捕获：行
    return |x| x + k; // #error(S002): so it can't be returned
}
