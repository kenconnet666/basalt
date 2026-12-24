// 别的语言里的内建：拼写只差大小写、下划线的提这里的那个；意思一样、这里是另一种写法的说怎么写
import std.io;

fn f(n: i64, s: []const u8) void {
    io.println($"{#enum_from_int(u8, n)}"); // #error(S001): unknown builtin '#enum_from_int': a conversion is written 'x as T'
    io.println($"{#intCast(n)}"); // #error(S001): unknown builtin '#intCast': a conversion is written 'x as T'
    io.println($"{#sizeof(i32)}"); // #error(S001): unknown builtin '#sizeof'; did you mean '#size_of'?
    io.println($"{#bitCast(u64, n)}"); // #error(S001): unknown builtin '#bitCast'; did you mean '#bit_cast'?
    io.println($"{#truncate(u8, n)}"); // #error(S001): unknown builtin '#truncate': cutting the high bits off is '#trunc(T, x)'
    io.println($"{#typeInfo(i32)}"); // #error(S001): unknown builtin '#typeInfo': a type is looked into with '#fields(T)'
    io.println($"{#embed("a.txt")}"); // #error(S001): unknown builtin '#embed'; did you mean '#embed_file'?
    io.println($"{#line()}"); // #error(S001): unknown builtin '#line': where this is in the source is '#src()'
    io.println($"{#addWithOverflow(n, 1)}"); // #error(S001): unknown builtin '#addWithOverflow': write '#checked_add(a, b)'
    io.println($"{#sqr(2.0)}"); // #error(S001): unknown builtin '#sqr'; did you mean '#sqrt'?
    #assert(n > 0); // #error(S001): unknown builtin '#assert': write 'if (!cond) #panic("…")'
    #memcpy(s, s); // #error(S001): unknown builtin '#memcpy': write 'mem.copy(dst, src)'
    io.println($"{#frobnicate(n)}"); // #error(S001): unknown builtin '#frobnicate' (the builtins are listed in syntax.md section 11)
}

// 上面教的写法
fn taught(n: i64) void {
    const small = n as u8;
    const low = #trunc(u8, n);
    const bits = #bit_cast(u64, n);
    const size = #size_of(i32);
    const sum = #checked_add(n, 1) ?? 0;
    if (n < 0) #panic("negative");
    io.println($"{small} {low} {bits} {size} {sum} {#src().line} {#sqrt(2.0)}");
}

pub fn main() void {
    f(1, "a");
    taught(1);
}
