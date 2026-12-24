// 别的语言的库函数和运算符：函数名当值、"{n}" 没加 $、parseInt / int("12")、sum(xs)、x.floor()、a, b = b, a、>>>、<=>、?:、a.?、**=、=+、std.io.println
import std.io;
import std.core.fmt;
import std.core.mem;
import std.core.collections.{List};

fn library() void {
    var xs = List(i32).init(mem.c_allocator); // #error(S006): 'c_allocator' is a function: to use what it returns, call it ('c_allocator()'); as a value it needs a function type, 'Fn(…) R' or '*fn (…) R'
    const n: i32 = 5;
    io.println("n = {n}"); // #error(S118): this text has '{n}' in it, and 'n' is a variable here: without a '$' in front it's printed as written (the value goes in with $"…")
    io.println("{m} {} {n"); // 不是这里的名字、空的、没关上的：不报
    const a = parseInt("12"); // #error(S001): unknown function 'parseInt': text is read as a number with 'fmt.parse_int(i32, s, 10)' (import std.core.fmt); it can fail, so 'try' it or give a 'catch'
    const b = int("12"); // #error(S001): unknown function 'int': text is read as a number with 'fmt.parse_int(i32, s, 10)'
    const c = float("1.5"); // #error(S001): unknown function 'float': text is read as a number with 'fmt.parse_float(f64, s)'
    const d = Integer.parseInt("12"); // #error(S001): unknown name 'Integer': text is read as a number with 'fmt.parse_int(i32, s, 10)'
    var ys = [_]i32{ 3, 1, 2 };
    sort(&ys); // #error(S001): unknown function 'sort': it's a method of slices: 'xs.sort()' (it sorts in place)
    const e = sum(&ys); // #error(S001): unknown function 'sum': it's a method of slices: 'xs.sum()'
    const f = sorted(ys); // #error(S001): unknown function 'sorted': sorting is done in place, 'xs.sort()': to keep the original, copy it first ('mem.dupe(a, T, xs)')
    const x: f64 = 2.5;
    const g = x.floor(); // #error(S012): f64 has no method 'floor': math on a number is a builtin, written with '#': '#floor(x)', '#abs(x)', '#pow(x, 2)'
    std.io.println("x"); // #error(S001): unknown name 'std': a module is used by the name it's imported under: after 'import std.io;' it's 'io.println(…)'
    _ = .{ xs, a, b, c, d, e, f, g };
}

fn swap() void {
    var a: i32 = 1;
    var b: i32 = 2;
    _ = b;
    a, b = b, a; // #error(P001): one assignment sets one name: there's no 'a, b = b, a' (swap through a third, 'const t = a; a = b; b = t;')
}

fn two() void {
    const a = 1, b = 2; // #error(P001): each name gets its own declaration: 'const a = 1; const b = 2;'
}

fn shift(a: i32) i32 {
    return a >>> 1; // #error(P001): there's no '>>>' here: '>>' on an unsigned integer already shifts zeros in (convert first, '(x as u32) >> 1')
}

fn three_way(a: i32) i32 {
    return a <=> 2; // #error(P001): there's no '<=>' here: compare with '<', '==' and '>'
}

fn elvis(a: ?i32) i32 {
    return a ?: 0; // #error(P001): a value to use when it's null is written with '??': 'x ?? other'
}

fn zig_unwrap(a: ?i32) i32 {
    _ = a;
    return a.?; // #error(P001): taking the value out of an optional is written '.!' ('x.!' panics when it's null; 'x ?? other' gives another value instead)
}

fn power(x0: i32) i32 {
    var x = x0;
    x **= 2; // #error(P001): there's no '**=' here: write it out, 'x = x ** …'
    return x;
}

fn plus(x0: i32) i32 {
    var x = x0;
    x =+ 1; // #error(P001): '=+' isn't an operator: adding to a name is 'x += 1'
    return x;
}

fn unary_plus() i32 {
    return +1; // #error(P001): there's no unary '+' here: write the number as it is
}

// 上面教的写法
fn taught() !i32 {
    var xs = List(i32).init(mem.c_allocator());
    defer xs.deinit();
    xs.push(1);
    const n: i32 = 5;
    io.println($"n = {n}");
    const a = try fmt.parse_int(i32, "12", 10);
    const c = fmt.parse_float(f64, "1.5") catch 0;
    var ys = [_]i32{ 3, 1, 2 };
    ys.sort();
    const e = ys.sum();
    const g = #floor(c);
    var p: i32 = 1;
    var q: i32 = 2;
    const t = p;
    p = q;
    q = t;
    const u = (a as u32) >> 1;
    const o: ?i32 = null;
    var x = o ?? 0;
    x = x ** 2;
    x += 1;
    return a + e + (g as i32) + p + q + (u as i32) + x + xs.len() as i32;
}

pub fn main() void {
    io.println($"{taught() catch 0}");
    _ = .{ library, swap, two, shift, three_way, elvis, zig_unwrap, power, plus, unary_plus };
}
