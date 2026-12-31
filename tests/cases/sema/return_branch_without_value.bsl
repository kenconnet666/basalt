// return switch 的一支是 { … }、自己没有返回出去：要值的函数里是错（2026-12-31 以前悄悄接着往下跑）
fn four(n: u32) !u32 {
    if (n < 9) {
        return switch (n) {
            1 => { _ = n; }, // #error(S002): a branch used as a value must provide an expression or leave with return, break or continue (a block has no value of its own: set a 'var' inside it)
            2 => 2,
            else => error.big,
        };
    }
    return 5;
}

pub fn main() !void {
    _ = try four(1);
}
