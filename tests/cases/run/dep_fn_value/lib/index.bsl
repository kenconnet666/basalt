// 依赖包里的函数当值、只在编译期用到：体不生成（用到了才查），交给 Fn 的转接函数也不能生成
fn even(x: i32) bool {
    return x % 2 == 0;
}

fn odd(x: i32) bool {
    return x % 2 == 1;
}

const Rule = struct { target: type, on: bool };

fn rule(T: type, cond: $F) Rule {
    _ = cond;
    return .{ .target = T, .on = true };
}

pub const app = rule(i32, even);

/// 运行时用到的照常生成
pub fn check() Fn(i32) bool {
    return odd;
}
