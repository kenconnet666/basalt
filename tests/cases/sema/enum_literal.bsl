// 枚举字面量只在编译期有：存进变量要写类型；落到枚举上不是成员的报错（在实例里落的地方报，附注指到调用处）

const Color = enum { red, green };

fn pick(comptime c: $C) Color {
    return c; // #error(S012): has no member
}

fn f() void {
    var x = .foo; // #error(S006): needs a type for its enum literal
    _ = x;
    const y: Color = .red;
    _ = y;
    _ = pick(.blue);
}

// 包着枚举字面量的 ?T（T 是收来的 .left）：没有可查的成员，照常包成可空，再报它只在编译期有。
// 以前照类型重新查 .名字 又回到自己，栈溢出（语言服务打开这样的文件就退了，2026-12-23）
fn maybe(comptime x: $T, on: bool) bool {
    _ = x;
    const y: ?T = if (on) .left else null; // #error(S019): only exists at compile time
    const z: ?T = .right; // #error(S019): only exists at compile time
    _ = z;
    return y != null;
}

fn g() void {
    _ = maybe(.left, true);
}
