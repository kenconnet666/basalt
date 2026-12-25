// 带着改法的几条报错的说法：给 const 赋值（没落地的常量、模块里的）、字面量缺的字段合成一条、枚举没有这个成员时把成员列出来
const Size = struct { w: f32, h: f32, deep: bool };
const Mode = enum { fast, slow };
const limit = Size{ .w = 1, .h = 2, .deep = false };

fn consts() void {
    const k = 5;
    k = 6; // #error(S009): 'k' is declared 'const': declare it with 'var' to change it
    const n: i32 = 1;
    n = 2; // #error(S009): 'n' is declared 'const': declare it with 'var' to change it
    limit.w = 3; // #error(S009): 'limit' is declared 'const': declare it with 'var' to change it
}

fn literals() void {
    _ = Size{ .w = 1 }; // #error(S002): missing fields 'h', 'deep' of 'Size'
    _ = Size{ .w = 1, .h = 2 }; // #error(S002): missing field 'deep' of 'Size'
    const m: Mode = .quick; // #error(S012): Mode has no member 'quick' (it has fast, slow)
    _ = m;
    const s: Mode = .slo; // #error(S012): Mode has no member 'slo'; did you mean 'slow'?
    _ = s;
}

fn loops(xs: []const i32, p: ?Size) void {
    for x, i in xs { // #error(S010): for has 1 sequences but 2 captures: an index comes from a second sequence
        _ = x;
        _ = i;
    }
    _ = p.w; // #error(S002): this is ?Size: write '?.w' (null when it's empty) or '.!.w'
    return 1; // #error(S002): 'loops' returns void; remove the value
}
