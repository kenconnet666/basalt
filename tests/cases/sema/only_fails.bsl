// !noreturn 的函数不许正常走到末尾；出了错照旧要处理
fn maybe(x: bool) !noreturn { if (x) return error.no; } // #error(S014)
fn fail() !noreturn { return error.no; }
fn forget() void { fail(); } // #error(S002)
fn after() !i32 {
    try fail();
    return 1; // #error(S104)
}

pub fn main() void {
    forget();
    untyped();
    maybe(true) catch {};
    _ = after() catch 0;
}

fn untyped() void {
    const n = fail() catch 3; // #error(S006)
    _ = n;
}
