// 捕获的编译期检查（syntax.md 第 7、11 节）：|*x| 要能指进去、能改（被 switch / 可选的是 var 的变量或者经指针），
// 指向 const 的不能改；解构只认结构体的载荷；for 的区间只能有一个 0..；lambda 的参数没有 |*x|
const Vec2 = struct { x: i32, y: i32 };
const Shape = union(enum) { circle: i32, rect: Vec2 };

fn make() Shape {
    return .{ .circle = 1 };
}

fn f(s: Shape, xs: []const i32, opt: ?i32) void {
    switch (make()) { // #error(S016): changes the switched value: switch on a variable
        .circle => |*r| _ = r,
        .rect => {},
    }
    switch (s) { // #error(S009): changes the switched value: switch on a variable
        .circle => |*r| r.* = 2, // #error(S009): can't assign through a constant
        .rect => |.{ .x, .z }| _ = x, // #error(S012): has no field 'z'
    }
    switch (s) {
        .circle => |.{ .x }| _ = x, // #error(S002): only a struct can be destructured, found i32
        .rect => {},
    }
    for (xs) |*x| x.* = 0; // #error(S009): can't assign through a constant
    for (xs, 0.., 0..) |x, i, j| { // #error(S005): the only range is one '0..'
        _ = x;
        _ = i;
        _ = j;
    }
    if (opt) |*v| _ = v; // #error(S009): '|*x|' changes the optional's value
}

fn apply(v: Vec2, g: Fn(Vec2) i32) i32 {
    return g(v);
}

// 模式：捕获、lambda 的参数和解构同一套检查
fn patterns(ps: []const Vec2) void {
    for (ps) |.{ a, b }| { // #error(S002): '.{ a, b }' destructures a tuple, found Vec2
        _ = a + b;
    }
    for (ps, 0..) |.{ .x, .w }, i| { // #error(S012): has no field 'w'
        _ = x + w;
        _ = i;
    }
    _ = apply(ps[0], |.{ .x, .y = .{ .q } }| x + q); // #error(S002): only a struct can be destructured, found i32
    _ = apply(ps[0], |*v| v.x); // #error(S005): a lambda parameter is a name or a pattern
    const .{ m, n, o } = .{ 1 as i32, 2 as i32 }; // #error(S002): has 2 elements, the pattern has 3
    _ = m + n + o;
}
