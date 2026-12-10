// 运算符重载的编译期检查（syntax.md 第 6 节）：没写的运算符、没写 operator== 的结构体用 ==、operator 函数要写在类型里
// #batch: 3
const Vec2 = struct {
    x: f32,
    y: f32,

    pub fn operator+(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
};

fn operator+(a: i32, b: i32) i32 { // #error(S005): goes inside a struct
    return a + b;
}

fn use(a: Vec2, b: Vec2) void {
    _ = a - b; // #error(S012): has no 'operator-'
    _ = a == b; // #error(S012): add '@derive(.eq)'
    _ = a + 1; // #error(S012): has no 'operator+' taking integer literal
    _ = -a; // #error(S012): has no 'operator-' with one parameter
}
