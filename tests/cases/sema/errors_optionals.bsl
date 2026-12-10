// 可选和错误的编译期检查（syntax.md 第 9、10 节）：能静态查出来的都是编译错误
// #batch: 2
const E = error{ empty, too_long };

fn parse(s: []const u8) E!u32 {
    if (s.len == 0) return error.empty;
    if (s.len > 8) return error.bad; // #error(S002): error.bad is not in E
    return 1;
}

fn plain() u32 {
    const n = try parse("1"); // #error(S020): the function must return an error union
    return n;
}

fn handle() void {
    parse("1"); // #error(S002): the error of this call is ignored
    const x: u32 = null; // #error(S002): 'null' needs an optional type
    const y: u32 = 5;
    _ = y orelse 0; // #error(S002): 'orelse' needs an optional
    _ = y.?; // #error(S002): '.?' needs an optional
    _ = x;
}

fn other() !void {
    errdefer handle();
}

fn not_err() void {
    errdefer handle(); // #error(S002): 'errdefer' only runs when the function returns an error
}
