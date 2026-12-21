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
