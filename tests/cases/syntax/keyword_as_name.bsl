// 字段、成员的名字可以就是关键字（JSON 里的 error、if）：点后面的、成员声明里后面跟着冒号 / 逗号的只能是名字。
// 别处（变量、函数、类型）要名字的地方写了关键字：说它是关键字、带上反引号就是名字（带改法）；Self 不能声明，单独说。
// 名字没读出来的声明不再连带报“局部变量要初值”
const Reply = struct {
    error: i32 = 0,
    return: bool = false,
};

const Kind = enum {
    defer,
    other,
    null,
};

const Step = union(enum) {
    if: i32,
    switch,
};

fn f(n: i32) i32 {
    const defer = n; // #error(P001): expected a name, found the keyword 'defer': as a name it's written in backticks, '`defer`'
    return n;
}

fn g(n: i32) i32 { // 后面用它的地方照名字读，不再报一遍
    const distinct = n; // #error(P001): expected a name, found the keyword 'distinct': as a name it's written in backticks
    const r = Reply{ .error = distinct, .return = h(distinct) };
    return distinct;
}

fn h(error: i32) bool { return h(error); } // #error(P001): expected a name, found the keyword 'error'

const Self = Reply; // #error(P001): 'Self' can't be declared: it always means the type whose braces it's written in; give this another name

const Fine = struct {
    `error`: i32 = 0,
};

pub fn main() void {
    const `defer` = Fine{ .`error` = f(1) };
    _ = `defer`.`error`;
    const r = Reply{ .error = 2, .return = true };
    const s = Step{ .if = r.error };
    const k: Kind = if (r.return) .defer else .null;
    _ = switch (s) { .if => |n| n, .switch => k as i32 };
}
