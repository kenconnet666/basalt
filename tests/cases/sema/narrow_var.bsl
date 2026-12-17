// 这些情况判过空也不能当载荷用（不然运行时可能读到空值）
fn find(x: i32) ?i32 {
    if (x < 0) return null;
    return x;
}

fn reassigned() i32 {
    var x = find(1);
    if (x == null) return 0;
    x = find(2);
    return x; // #error(S002): expected i32
}

fn in_branch(flag: bool) i32 {
    var x = find(1);
    if (x == null) return 0;
    if (flag) x = null;
    return x; // #error(S002): expected i32
}

fn in_loop() i32 {
    var x = find(1);
    if (x == null) return 0;
    var n: i32 = 0;
    while (n < 3) {
        n += x; // #error(S002): expected i32
        x = find(n);
    }
    return n;
}

fn address_taken() i32 {
    var x = find(1);
    const p = &x;
    if (x == null) return 0;
    p.* = null;
    return x; // #error(S002): expected i32
}

fn closure_writes() i32 {
    var x = find(1);
    const clear: Fn() void = || => {
        x = null;
    };
    if (x == null) return 0;
    clear();
    return x; // #error(S002): expected i32
}

fn closure_reads_var() i32 {
    var x = find(1);
    if (x == null) return 0;
    const read: Fn() i32 = || => x; // #error(S002): expected i32
    x = find(-1);
    return read();
}

fn or_side(a: ?i32) bool {
    return a != null or a > 0; // #error(S002): can't compare
}

pub fn main() void {
    _ = reassigned() + in_branch(true) + in_loop() + address_taken() + closure_writes() + closure_reads_var();
    _ = or_side(null);
}
