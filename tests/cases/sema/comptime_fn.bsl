// comptime fn 的边界：实参要编译期就知道；不能当函数指针；没有东西可以导出
comptime fn twice(n: u32) u32 { return n * 2; }

comptime fn checked(n: u32) u32 {
    if (n > 8) #compile_error("too many"); // #error(S029): too many
    return n;
}

comptime export fn exported() u32 { return 1; } // #error(P001): nothing of it to export

fn at_run_time(n: u32) u32 {
    return twice(n); // #error(S028): 'n' is only known at run time
}

pub fn main() void {
    _ = at_run_time(1);
    _ = checked(4);
    _ = checked(9); // 报在 checked 里，附注指到这里
    const f: *const fn (u32) u32 = twice; // #error(S019): it runs only while compiling, so there's no function to hand over
    _ = f(1);
}
