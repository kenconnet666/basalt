// 错误的编译期检查（syntax.md 第 10 节）
const E = error{ a, b };
const F = error{ a, c };

fn e1() E!u32 => 1;
fn f1() F!u32 => 2;

fn g(maybe: ?u32) E!u32 {
    _ = maybe catch 0; // #error(S002): use 'orelse' to handle null
    _ = maybe catch |cause| return cause; // #error(S002): use 'orelse' to handle null
    _ = e1() orelse 0; // #error(S002): handle the error first
    _ = e1(); // #error(S002): cannot discard
    _ = e1() catch |cause| return cause;
    const x = f1() catch |cause| return cause; // #error(S002): error.c is not in E
    if (maybe) |v| _ = v else |e| _ = e; // #error(S002): 'else |e|' needs an error union
    if (e1()) |v| _ = v; // #error(S002): needs 'else |e|'
    switch (e1() catch |err| return err) {
        else => {},
    }
    const y = e1() catch |err| switch (err) { // #error(S021): doesn't handle error.b
        error.a => 0,
    };
    _ = e1() catch |err| switch (err) {
        error.a, error.b => 0,
        error.c => 1, // #error(S002): error.c is not in E
    };
    _ = e1() catch 0;
    const z: E!u32 = f1(); // #error(S002): error.c is not in E
    _ = z; // #error(S002): cannot discard
    return x + y;
}

fn h() void {
    errdefer {} // #error(S002): 'errdefer' only runs when the function returns an error
    e1(); // #error(S002): the error of this call is ignored
}

pub fn main() void {
    _ = g(null) catch 0;
    h();
}
