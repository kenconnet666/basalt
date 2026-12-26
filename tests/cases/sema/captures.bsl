// 捕获的编译期检查（syntax.md 第 7、11 节）：|*x| 在能改的位置上是 *T、别的是 *const T（只看不拷），
// 指向 const 的不能改；解构只认结构体的载荷；for 的区间只能有一个 0..；lambda 的参数没有 |*x|
const Vec2 = struct { x: i32, y: i32 };
const Shape = union(enum) { circle: i32, rect: Vec2 };

fn make() Shape {
    return .{ .circle = 1 };
}

fn f(s: Shape, xs: []const i32, opt: ?i32) void {
    switch (make()) {
        .circle => |*r| _ = r.* + 1,
        .rect => {},
    }
    switch (s) {
        .circle => |*r| r.* = 2, // #error(S009): can't assign through a constant
        .rect => |.{ .x, .z }| _ = x, // #error(S012): has no field 'z'
    }
    switch (s) {
        .circle => |.{ .x }| _ = x, // #error(S002): only a struct can be destructured, found i32
        .rect => {},
    }
    for *x in xs { x.* = 0; } // #error(S009): can't assign through a constant
    for x, i, j in xs, [0..), [0..) { // #error(S005): the only range is one '[0..)'
        _ = x;
        _ = i;
        _ = j;
    }
    if (opt) |*v| v.* = 1; // #error(S009): can't assign through a constant
}

fn apply(v: Vec2, g: Fn(Vec2) i32) i32 {
    return g(v);
}

// 模式：捕获、lambda 的参数和解构同一套检查
fn patterns(ps: []const Vec2) void {
    for .{ a, b } in ps { // #error(S002): '.{ a, b }' destructures a tuple or an array, found Vec2
        _ = a + b;
    }
    for .{ .x, .w }, i in ps, [0..) { // #error(S012): has no field 'w'
        _ = x + w;
        _ = i;
    }
    _ = apply(ps[0], |.{ .x, .y = .{ .q } }| => x + q); // #error(S002): only a struct can be destructured, found i32
    _ = apply(ps[0], |*v| => v.x); // #error(S005): a lambda parameter is a name or a pattern
    const .{ m, n, o } = .{ 1 as i32, 2 as i32 }; // #error(S002): has 2 elements, the pattern has 3
    _ = m + n + o;
}
