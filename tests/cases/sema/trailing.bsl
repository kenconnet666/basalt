// 尾随块的编译期检查（syntax.md 第 13.1 节）
// #batch: 4
fn plain(body: Fn() void) void {
    body();
}

inline fn no_fn(x: i32) void {
    _ = x;
}

inline fn fails(body: Fn() void) !void {
    body();
}

inline fn pass_two(body: Fn(i32, i32) void) void {
    body(1, 2);
}

inline fn keeps(body: Fn() void) void {
    const copy = body;
    copy();
}

inline fn value(body: Fn() i32) void {
    _ = body();
}

fn uses() !void {
    plain() {} // #error(S010): a trailing block goes to an 'inline fn'
    no_fn(1) {} // #error(S010): a trailing block goes to an 'inline fn'
    fails() {} // #error(S002): the error of this call is ignored
    try fails() {}
    pass_two() |a| { // #error(S010): this trailing block takes 1 value, and the inline fn passes 2
        _ = a;
    }
    value() {} // #error(S010): a trailing block gives no value
    keeps() { // #error(S002): 'body' is the pasted block: it can only be called here
        _ = 1;
    }
}
