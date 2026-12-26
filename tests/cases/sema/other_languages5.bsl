// 别的语言里随手就调的函数和对象：说这里怎么写（教的写法在 taught 里，编得过）；C 式的数数循环、不带括号的区间照这里的写法接着查
import std.io;
import std.io.process;
import std.core.mem;
import std.core.seq;
import std.core.fmt;

const P = struct { x: i32 };

fn limit() usize {
    return 3;
}

fn functions(xs: []const i32, f: f64) void {
    const a = len(xs); // #error(S001): unknown function 'len': the length is the field 'len': write 'x.len'
    const b = sizeof(P); // #error(S001): unknown function 'sizeof': the size of a type is '#size_of(T)'
    const c = int(f); // #error(S001): unknown function 'int': convert with 'as': 'x as i32'
    const d = str(f); // #error(S001): unknown function 'str': a value turns into text inside an interpolated string: 'io.println($"{x}")' prints it, 'fmt.alloc_print(a, $"{x}")' builds the text
    const e = min(1, 2); // #error(S001): unknown function 'min': it's a builtin, written with '#'
    const g = sqrt(f); // #error(S001): unknown function 'sqrt': it's a builtin, written with '#'
    assert(f > 0); // #error(S001): unknown function 'assert': there's no assert: write 'if (!cond) #panic("…")' (in a test, 'try #expect(cond)')
    const p = malloc(8); // #error(S001): unknown function 'malloc': memory comes from an allocator: 'mem.alloc(a, T, n)' with 'mem.free(a, s)'
    printf("%d", 1); // #error(S001): unknown function 'printf': printing is 'io.println(…)' (import std.io)
    exit(1); // #error(S001): unknown function 'exit': leave the program with 'process.exit(code)' (import std.io.process)
    helper(1); // #error(S001): unknown function 'helper'
    _ = .{ a, b, c, d, e, g, p };
}

fn objects(xs: []const i32) void {
    console.log(xs.len); // #error(S001): unknown function 'console.log': printing is 'io.println(…)' (import std.io)
    const r = Math.sqrt(2.0); // #error(S001): unknown name 'Math': math is the builtins ('#sqrt(x)', '#min(a, b)', '#abs(x)', …) and the module std.core.math
    const m = xs.map(|x| => x + 1); // #error(S012): []const i32 has no method 'map': chains start from 'seq.items(xs)': 'seq.items(xs).filter(…).map(…)' (import std.core.seq)
    _ = .{ r, m };
}

fn loops(xs: []const i32) i32 {
    var n: i32 = 0;
    for (var i = 0; i < xs.len; i += 1) { // #error(P001): a counting loop is written 'for i in [lo..hi) { … }' ('[lo..hi]' takes hi)
        n += xs[i];
    }
    for (int i = 1; i <= 3; i++) { // #error(P001): a counting loop is written 'for i in [lo..hi) { … }'
        n += wrong; // #error(S001): unknown name 'wrong'
    }
    for (var i = 0; i < limit(); ++i) { // #error(P001): a counting loop is written 'for i in [lo..hi) { … }'
        n += 1;
    }
    for i in 0..xs.len { // #error(P001): write the range with brackets: '[lo..hi)' leaves hi out, '[lo..hi]' takes it, '[lo..)' has no end
        n += xs[i];
    }
    for i in range(3) { // #error(S001): unknown function 'range': a range is written with brackets: '[0..n)' leaves n out, '[lo..hi]' takes hi
        n += i;
    }
    return n;
}

fn countdown() void {
    for (var i = 10; i > 0; i -= 1) { // #error(P001): write 'for item in items { ... }' or 'for i in [lo..hi) { ... }'; a loop that counts another way is a 'while'
    }
}

// 上面教的写法
fn taught(a: mem.Allocator, xs: []const i32, f: f64) i32 {
    var n = xs.len as i32 + #size_of(P) as i32 + f as i32 + #min(1, 2);
    const text = fmt.alloc_print(a, $"{f}");
    defer mem.free(a, text);
    if (!(#sqrt(f) >= 0)) #panic("negative");
    const buf = mem.alloc(a, u8, 8);
    defer mem.free(a, buf);
    const one = mem.create(a, P);
    defer mem.destroy(a, one);
    one.x = text.len as i32;
    for x in seq.items(xs).filter(|x| => x > 1).map(|x| => x + 1) { n += x; }
    for i in [0..xs.len) { n += xs[i]; }
    for i in [1..3] { n += i as i32; }
    io.println($"{n + one.x}");
    if (n < 0) process.exit(1);
    return n;
}

pub fn main() void {
    const xs = [_]i32{ 1, 2, 3 };
    functions(&xs, 1.5);
    objects(&xs);
    _ = loops(&xs);
    countdown();
    _ = taught(mem.c_allocator(), &xs, 1.5);
}
