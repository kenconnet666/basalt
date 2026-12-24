// 别的语言的声明和字面量：返回类型前的 -> 和 :、[1, 2, 3]、{1, 2, 3}、s[1:3]、s[-1]、x => …、List<T>、for 的几种写法、do-while、then
import std.io;
import std.core.mem;
import std.core.collections.{List};

fn add(a: i32, b: i32) -> i32 { // #error(P001): the return type follows the ')' directly, without '->': 'fn f(a: i32) i32'
    return a + b;
}

fn sub(a: i32, b: i32): i32 { // #error(P001): the return type follows the ')' directly, without ':': 'fn f(a: i32) i32'
    return a - b;
}

fn apply(f: Fn(i32) i32, x: i32) i32 {
    return f(x);
}

fn literals() i32 {
    const xs = [1, 2, 3]; // #error(P001): an array is written with its type in front, '[_]i32{ 1, 2, 3 }' (just '.{ 1, 2, 3 }' where the type is known)
    const ys: [3]i32 = {1, 2, 3}; // #error(P001): a list of values in braces is written with a dot in front: '.{ 1, 2, 3 }'
    const d = {"a": 1}; // #error(P001): there's no map literal here: a struct value is '.{ .name = value }'
    const s = "hello";
    const t = s[1:3]; // #error(P001): a slice is written with '..': 's[lo..hi]' (hi left out)
    const u = s[-1]; // #error(S002): an index counts from the front; from the back it's written with '^' ('xs[^1]' is the last one)
    const a = apply(x => x + 1, 1); // #error(P001): a lambda's parameters go between bars: '|x| => x + 1'
    const b = apply((x) => x + 1, 1); // #error(P001): a lambda's parameters go between bars: '|x| => x + 1'
    var list: List<i32> = .{}; // #error(P001): type arguments go in parentheses: 'List(i32)'
    _ = .{ xs, ys, d, t, u, list };
    return a + b;
}

fn loops(zs: []const i32) i32 {
    var n: i32 = 0;
    for x of zs { n += x; } // #error(P001): a loop goes 'for item in items' ('in', not 'of')
    for (x in zs) { n += x; } // #error(P001): a loop over items is written 'for item in items { … }' (no parentheses)
    for (const x of zs) { // #error(P001): a loop over items is written 'for item in items { … }' (no parentheses)
        n += x + wrong; // #error(S001): unknown name 'wrong'
    }
    for (auto x : zs) { n += x; } // #error(P001): a loop over items is written 'for item in items { … }' (no parentheses)
    do { n += 1; } while (n < 3); // #error(P001): there's no 'do … while' here: write 'while (true) { …; if (!cond) break; }'
    const k: i32 = if (n > 0) then 1 else 2; // #error(P001): there's no 'then' here: 'if (cond) a else b'
    return n + k;
}

// 上面教的写法
fn taught(a: mem.Allocator, zs: []const i32) i32 {
    const xs = [_]i32{ 1, 2, 3 };
    const ys: [3]i32 = .{ 1, 2, 3 };
    const s = "hello";
    const t = s[1..3];
    const u = s[^1];
    var list: List(i32) = List(i32).init(a);
    defer list.deinit();
    var n = apply(|x| => x + 1, 1) + xs[0] + ys[^1] + (t.len as i32) + (u as i32);
    for x in zs { n += x; }
    while (true) {
        n += 1;
        if (!(n < 3)) break;
    }
    const k: i32 = if (n > 0) 1 else 2;
    list.push(n + k);
    return list.items[0];
}

pub fn main() void {
    const zs = [_]i32{ 1, 2, 3 };
    io.println($"{add(1, 2)} {sub(1, 2)} {literals()} {loops(&zs)} {taught(mem.c_allocator(), &zs)}");
}
