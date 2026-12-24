// 别的语言带过来的写法：Rust / Kotlin 的 if c { a } else { b }（块当值）、Java / C# 的 default =>——各报一条、带改法，
// 照这里的写法接着解析，后面不连带报错（basalt fix 改完就能过）
import std.io;
import std.core.mem;

fn size(n: i32) []const u8 {
    return if (n > 3) { "big" } // #error(P001): a block has no value here (its last line isn't its result): write the value without the braces, 'if (cond) a else b'
        else { "small" }; // #error(P001): a block has no value here
}

fn step(n: i32) i32 {
    const v = if (n > 3) { n * 2 } else if (n > 1) n + 1 else 0; // #error(P001): a block has no value here
    return v;
}

fn word(n: i32) []const u8 {
    return switch (n) {
        1 => "one",
        default => "many", // #error(P001): the prong for everything else is 'else => …' here
    };
}

// 不算的：照常的块、空块、以调用结尾的（只是漏了分号，照旧说缺分号）
fn plain(n: i32) void {
    if (n > 3) { io.println("big"); } else {}
    if (n > 3) { io.println("big") } // #error(P001): expected ';', found '}'
}

// for (k, v) in m：圆括号里一对名字——没写 enumerate 的多半是映射的键和值，两种写法都说
fn pairs(m: []const i32) void {
    for (k, v) in m { // #error(P001): a loop takes one name per sequence, not a pair: a map gives one item holding both, 'for e in m { … e.key … e.value … }'; an index comes from a second sequence, 'for x, i in xs, [0..) { … }'
        _ = k + v;
    }
    _ = m;
}

// a.free(xs)（Zig 的习惯）：Allocator 的 free 是底下的接口（指针、大小、对齐），带类型的是 mem.free(a, xs)
fn drop(a: mem.Allocator, xs: []u32) void {
    a.free(xs); // #error(S010): 'Allocator.free' takes 3 arguments, got 1; the function 'mem.free' of that module is likely what's meant: 'mem.free(x, …)'
}

// struct(T) { … }（想写带类型参数的结构体）、anytype（Zig 的）：说这里怎么写
const Stack = struct(T) { // #error(P001): a struct takes no parameters: a type with type parameters is declared like a function, 'const Stack(T: type) = struct { … };'
    n: u32 = 0,
};

fn count(xs: []const anytype) usize { // #error(S001): unknown type 'anytype': a parameter of any type names its type where it's first used, with a '$': 'x: $T' (later just 'T')
    return xs.len;
}

pub fn main() void {
    io.println($"{size(1)} {step(1)} {word(1)}");
    plain(1);
    pairs(&.{});
    drop(mem.c_allocator(), &.{});
}
