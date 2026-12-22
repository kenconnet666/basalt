// 依赖包里只在编译期当值用的函数：转接函数不引用没生成的原函数（原来是 invalid IR：Global is external；ORM 的 many_on 踩过）
// #output: 4 true false
import std.io;
import rules;

pub fn main() void {
    const f = rules.check();
    io.println($"{#size_of(rules.app.target)} {f(3)} {f(4)}");
}
