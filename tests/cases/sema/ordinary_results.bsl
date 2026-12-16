// 类型分支必须穷尽，错误值不能隐式传播。
const Failure = enum { bad };

fn missing(v: u32 | !Failure | null) void {
    switch v { // #error(S021): doesn't handle null
        u32 => {},
        !Failure => {},
    }
}

fn duplicate() u32 | u32 { // #error(S002): alternatives must be distinct
    return 1;
}

fn ambiguous() u8 | u32 {
    return 1; // #error(S002): multiple alternatives
}

fn wrong(v: u32 | bool) void {
    if v is !Failure {} // #error(S002): is not an alternative
}

fn absent() u32 | !Failure {
    return null; // #error(S002): does not include null
}

fn ordinary(v: u32 | !Failure) u32 | !Failure {
    errdefer {} // #error(S002): 'errdefer' only runs
    return v;
}

fn no_propagation(v: u32 | !Failure) void {
    _ = v catch |err| return err; // #error(S002): use 'switch' or 'if ... is ...'
    _ = v catch 0; // #error(S002): use 'switch' or 'if ... is ...'
}

fn no_leak(v: u32 | bool) u32 {
    if v is u32 {
        _ = v + 1;
    }
    return v; // #error(S002): expected u32
}
