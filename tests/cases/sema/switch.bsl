// switch 的编译期检查（syntax.md 第 7 节）：穷尽、重复的分支、捕获只在联合的变体上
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

// 捕获剩余联合载荷时，每个实际变体都要有值。
fn fallback_prongs(c: Color, s: Shape) void {
    switch (c) {
        else => |x| _ = x, // #error(S002): only a union
    }
    switch (s) {
        else => |x| _ = x, // #error(S002): '.none' carries no value
    }
}

// 带标签的 switch：continue :sw 要给下一个值；按位置捕获不行；不带标签的 continue 只认循环
fn labeled(s: Shape) void {
    sw: switch (s) {
        .circle => |*r| { // #error(S002): dispatches on its own copy
            _ = r;
            continue :sw; // #error(S013): takes the value to switch on next
        },
        .none => {},
    }
    continue :nowhere 1; // #error(S013): unknown label
    while (true) {
        inner: switch (s) {
            .circle => continue,
            .none => break :inner,
        }
    }
}
