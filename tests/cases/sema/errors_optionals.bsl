// 可选和错误的编译期检查（syntax.md 第 9、10 节）：能静态查出来的都是编译错误

fn parse(s: []const u8) !u32 {
    if (s.len == 0) return error.empty;
    if (s.len > 8) return error.bad;
    return 1;
}

fn plain() u32 {
    const n = try parse("1"); // #error(S002): 'try' passes the error to the caller
    return n;
}

fn handle() void {
    parse("1"); // #error(S002): the error of this call is ignored
    const x: u32 = null; // #error(S002): 'null' needs an optional type
    const y: u32 = 5;
    _ = y ?? 0; // #error(S002): '??' needs an optional
    _ = y.!; // #error(S002): '.!' needs an error union or an optional
    _ = x;
}
