// 运算符重载的编译期检查（syntax.md 第 6 节）：没写的运算符、没写 operator== 的结构体用 ==（放在可空里的也一样）、operator 函数要写在类型里
const Vec2 = struct {
    x: f32,
    y: f32,

    pub fn operator+(a: Vec2, b: Vec2) Vec2 {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
};

const Odd = struct {
    n: i32,

    pub fn operator*(a: Odd, k: i32) Odd {
        return .{ .n = a.n * k };
    }
    pub fn operator*(a: Odd, k: i32) Odd { // #error(S003): with these parameter types is declared twice
        return .{ .n = a.n * k };
    }
    pub fn operator()(a: Odd) i32 { // #error(S005): can't be overloaded
        return a.n;
    }
    pub fn operator+=(a: Odd, b: i32) Odd { // #error(S002): changes the value in place
        return .{ .n = a.n + b };
    }
    pub fn operator<(a: Odd, b: Odd) i32 {
        return a.n - b.n;
    }
};

fn odd(a: Odd, b: Odd) void {
    _ = a > b; // #error(S012): '>' is derived only from an 'operator<' that returns bool
    _ = a * 1.5; // #error(S012): has no 'operator*' taking float literal
    _ = a[0]; // #error(S002): can't index Odd
    _ = 3 in a; // #error(S012): 'in' calls 'contains'
    _ = 3 in [0..); // 省略的右端必须开放。
}

fn operator+(a: i32, b: i32) i32 { // #error(S005): goes inside a struct
    return a + b;
}

fn use(a: Vec2, b: Vec2) void {
    _ = a - b; // #error(S012): has no 'operator-'
    _ = a == b; // #error(S012): add '@derive(.eq)'
    const maybe: ?Vec2 = a;
    const other: ?Vec2 = null;
    _ = maybe == other; // #error(S012): add '@derive(.eq)'
    _ = maybe != other; // #error(S012): add '@derive(.eq)'
    _ = maybe == b; // #error(S012): add '@derive(.eq)'
    _ = a + 1; // #error(S012): has no 'operator+' taking integer literal
    _ = -a; // #error(S012): has no 'operator-' with one parameter
}
