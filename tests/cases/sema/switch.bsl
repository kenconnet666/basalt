// switch 的编译期检查（syntax.md 第 7 节）：穷尽、重复的分支、捕获只在联合的变体上
// #batch: 2
const Color = enum { red, green, blue };
const Shape = union(enum) { circle: f32, none };

fn f(c: Color, s: Shape, n: u32) u32 {
    switch (c) { // #error(S021): doesn't handle blue
        .red => {},
        .green => {},
    }
    switch (n) { // #error(S021): needs an 'else' prong
        1 => {},
    }
    switch (c) {
        .red, .green => {},
        .red => {}, // #error(S003): already handled
        .blue => {},
    }
    switch (s) {
        .circle => |r| _ = r,
        .none => |x| _ = x, // #error(S002): carries no value
    }
    return switch (c) {
        .red => 1,
        else => 2,
    };
}
