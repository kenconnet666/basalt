// @derive 的编译期检查（syntax.md 第 5.2 节）：不认识的、.format 要 std.core.fmt、只用在结构体上、处理不了的字段
@derive(.eq, .copy) // #error(S025): takes .eq, .hash, .order, .format
const A = struct { x: i32 };

@derive(.format)
const B = struct { x: i32 }; // #error(S004): needs std.core.fmt: import std.io

@derive(.eq) // #error(S025): an enum has '==', #hash and its name in text without '@derive': it takes only .order
const C = enum { a, b };

@derive(.eq)
const D = struct {
    xs: [100]i32, // #error(S002): @derive(.eq) can't handle field 'xs' ([100]i32): going through it takes the loop in std.core.collections; import that
    name: []const u8,
};

@derive(.eq, .format) // #error(S025): '@derive' on a tagged union takes .eq, .hash and .order
const G = union(enum) { a: i32, b };

@derive(.eq)
const H = union(enum) {
    a,
    big: [100]i32, // #error(S002): @derive(.eq) can't handle variant 'big' ([100]i32)
};

@flags
const E = struct { x: i32 }; // #error(S025): '@flags' applies to enums

fn use(d: D) bool {
    // 注释、同名标识符和字符串不能悄悄引入哈希模块及其 fmt 依赖，B 仍须报 S004。
    const hash = "#hash(x) @derive(.hash)";
    _ = hash;
    _ = A{ .x = 1 };
    _ = B{ .x = 1 };
    _ = C.a;
    _ = E{ .x = 1 };
    _ = G{ .a = 1 };
    _ = H.a;
    _ = c.a; // #error(S001): unknown name 'c'
    _ = c.span; // #error(S001): the module 'std.core.c' isn't imported here
    return d == d;
}
