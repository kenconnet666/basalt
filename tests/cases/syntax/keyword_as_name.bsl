// 要名字的地方写了关键字：说它是关键字、带上反引号就是名字（带改法）；Self 不能声明，单独说。
// 名字没读出来的声明不再连带报“局部变量要初值”
const Box = struct {
    error: i32 = 0, // #error(P001): expected a field, method or constant, found the keyword 'error': as a name it's written in backticks, '`error`'
};

const Kind = enum {
    defer, // #error(P001): expected a member, method or constant, found the keyword 'defer': as a name it's written in backticks, '`defer`'
    other,
};

fn f(n: i32) i32 {
    const defer = n; // #error(P001): expected a name, found the keyword 'defer': as a name it's written in backticks, '`defer`'
    return n;
}

const Self = Box; // #error(P001): 'Self' can't be declared: it always means the type whose braces it's written in; give this another name

const Fine = struct {
    `error`: i32 = 0,
};

pub fn main() void {
    const `defer` = Fine{ .`error` = f(1) };
    _ = `defer`.`error`;
}
