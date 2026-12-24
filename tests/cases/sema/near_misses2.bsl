// 别的语言的指针、错误、空值的写法：p->x、(*p).x、f()?、orelse、文本的 .equals；函数体里有错时不报“去掉 !”（S117）
import std.io;

const P = struct { x: i32 = 0, name: []const u8 = "" };

fn find(xs: []const i32, v: i32) !usize {
    for x, i in xs, [0..) { if (x == v) return i; }
    return error.not_found;
}

fn first(xs: []const i32) ?i32 {
    return if (xs.len == 0) null else xs[0];
}

// 体里的 ? 是语法错：照“没有会出错的地方”报 S117、带去掉 ! 的改法就把对的签名改坏了
fn run(p: *P, xs: []const i32) !usize {
    p->x = 2; // #error(P001): there's no '->' here: a pointer's fields are reached with '.' ('p.x')
    (*p).x = 4; // #error(S002): '*p' is a pointer type here: what 'p' points at is 'p.*' (its fields are reached directly, 'p.x')
    const at = find(xs, 2)?; // #error(P001): there's no postfix '?': an error is passed up with 'try' in front ('try f()')
    const at2 = find(xs, p.x)? + 1; // #error(P001): there's no postfix '?': an error is passed up with 'try' in front
    const f = first(xs) orelse 0; // #error(P001): 'orelse' is written '??' here
    const g: usize = if (at > 0) 1 else 2;
    const h: usize = at > 0 ? 1 : 2; // #error(P001): there's no '?:' here: write 'if (cond) a else b'
    if (p.name.equals("a")) return at + at2; // #error(S012): []const u8 has no method 'equals': text is compared with '==' ('a == b')
    return at + (f as usize) + g + h;
}

// 上面教的写法
fn taught(p: *P, xs: []const i32) !usize {
    p.x = 2;
    p.*.x = 4;
    const whole: P = p.*;
    const at = try find(xs, 2);
    const at2 = try find(xs, whole.x) + 1;
    const f = first(xs) ?? 0;
    if (p.name == "a") return at + at2;
    return at + (f as usize);
}

pub fn main() void {
    var p = P{};
    const n = (run(&p, &.{ 1, 2 }) catch 0) + (taught(&p, &.{ 1, 2 }) catch 0);
    io.println($"{n}");
}
