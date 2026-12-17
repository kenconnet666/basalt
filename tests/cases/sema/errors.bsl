// 错误的编译期检查（syntax.md 第 10 节）；switch 按推断出的种类核对见 error_switch.bsl

fn e1(n: u32) !u32 {
    if (n == 0) return error.a;
    if (n == 1) return error.b;
    return n;
}

fn g(maybe: ?u32) !u32 {
    _ = maybe catch 0; // #error(S002): use '??' to handle null
    _ = try maybe; // #error(S002): use '??' to handle null
    _ = e1(2) ?? 0; // #error(S002): handle the error first
    _ = e1(2); // #error(S002): cannot discard
    _ = try e1(2);
    if (maybe) |v| _ = v else |e| _ = e; // #error(S002): 'else |e|' needs an error union
    if (e1(2)) |v| _ = v; // #error(S002): needs 'else |e|'
    switch (try e1(2)) {
        else => {},
    }
    const y = e1(3) catch |err| switch (err) { // #error(S021): doesn't handle error.b
        error.a => 0,
    };
    _ = e1(4) catch |err| switch (err) { // #error(S021): 'error.c' can't happen here
        error.a, error.b => 0,
        error.c => 1,
    };
    _ = e1(5) catch 0;
    const z: !u32 = e1(6);
    _ = z; // #error(S002): cannot discard
    return y;
}

fn h() void {
    e1(7); // #error(S002): the error of this call is ignored
}

pub fn main() void {
    _ = g(null) catch 0;
    h();
}
