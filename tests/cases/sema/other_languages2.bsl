// 别的语言的写法（第二批）：参数、字面量、修饰词、===、try 块、导入……
import std.io;
import "std/mem"; // #error(P001): 'import' takes a module path, not a file name in quotes: 'import std.io;'
using std.core; // #error(P001): a module is brought in with 'import': 'import std.io;' (names from it: 'import std.io.{println};')

const P = struct { x: i32 = 0, y: i32 = 0 };
const Color = enum { red, green };

fn c_style(i32 a, b: i32) i32 { // #error(P001): a parameter is written 'NAME: TYPE'
    return a + b;
}

fn go_style(a i32, b: i32) i32 { // #error(P001): a parameter is written 'NAME: TYPE'
    return a + b;
}

public fn shown() i32 { // #error(P001): 'public' is written 'pub' here
    return 1;
}

static fn hidden() i32 { // #error(P001): there's no 'static' here: a declaration without 'pub' is private to its file
    return 2;
}

fn fails() !i32 {
    if (shown() == 2) return error.bad;
    return 1;
}

pub fn main() void {
    var n: i32 = c_style(1, 2) + go_style(3, 4) + hidden(); // 上面几个函数都声明出来了
    if (n === 1) n = 2; // #error(P001): '===' is written '==' here
    if (n !== 1) n = 3; // #error(P001): '!==' is written '!=' here
    const p = P{ x: 1, .y = 2 }; // #error(P001): a field in a literal is written '.NAME = value'
    const q = P{ x = 3 }; // #error(P001): a field in a literal is written '.NAME = value'
    n += p.x + p.y + q.x; // p、q 照字面量解析出来了
    // 解析不下去的：只报这一句
    const c = Color::red; // #error(P001): '::' is written '.' here ('Color.red', 'io.println')
    var m i32 = 1; // #error(P001): the type follows a colon: 'var NAME: TYPE = …'
    const w = (i64)n; // #error(P001): a conversion is written after the value: 'x as i32'
    const v = 1 if n == 1 else 2; // #error(P001): a conditional value puts the condition first: 'if (cond) a else b'
    const f = (a: i32) => a + 1; // #error(P001): a lambda's parameters go between bars: '|a: i32| => a + 1'
    io.println(f"n = {n}"); // #error(P001): text with values in it is written with a '$' in front: '$"n = {n}"'
    loop { // #error(P001): there's no 'loop' here: write 'while (true) { … }'
        break;
    }
    try { // #error(S005): there's no 'try { … } catch' block here: put 'try' before each call that can fail ('try f();' hands the error to the caller), or handle it right there ('f() catch |e| { … };')
        n = fails();
    } catch (e) {
        n = 0;
    } finally {
        n += 1;
    }
    println("x"); // #error(S001): unknown function 'println': printing is 'io.println(…)' (import std.io)
    io.println($"{n} {fails() catch 0}");
}

int add(int a, int b) { // #error(P001): a function is declared 'fn NAME(a: TYPE) RETURN_TYPE { … }': 'fn' first, the return type after the ')'
    return a + b;
}
