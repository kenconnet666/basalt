// run/paste_modules.bsl 用的模块：别的模块里的 inline fn（体在这个模块里查：用得到它的私有函数和全局变量）
var calls: u32 = 0;

fn note() void {
    calls += 1;
}

pub fn count() u32 => calls;

/// 每个元素交给块
pub inline fn each(xs: []const i32, body: Fn(i32) void) void {
    note();
    for (xs) |x| body(x);
}

/// 第一个满足条件的下标
pub inline fn find(xs: []const $T, pred: Fn(T) bool) ?usize {
    note();
    for (xs, 0..) |x, i| {
        if (pred(x)) return i;
    }
    return null;
}
