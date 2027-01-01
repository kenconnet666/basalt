// 照别的语言的习惯写（2026-12-31，写带公式的表格、实体组件系统时撞出来的）
fn each(ctx: $S, f: *fn (S, i32) void) void { f(ctx, 1); }
fn run(f: *const fn (i32) void) void { f(2); }

// 自己的函数叫 function、func：能定义就能调
fn function(n: i32) i32 { return n + 1; }
fn func(n: usize) usize { return n; }

comptime fn place() comptime_int { return 3; } // #error(S001): a number worked out while compiling has an ordinary type

pub fn main() void {
    const k = function(3);
    var total: i32 = k;
    each(&total, |t, x| => { t.* += x + k; }); // #error(S002): hand it over with the value the lambda is given ('.{ .k, … }')
    run(|x| => { total += x; }); // #error(S002): or take the function as 'Fn(…)', which keeps what it uses
    const g = function(x) { return x + 1; }; // #error(P001): a function value is a lambda
    for i in [0..func(2)) { _ = i; }
    if (func(1) in [0..3) and function(1) == 2) return;
    _ = place();
}
