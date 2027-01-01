// 虚拟机、数独、文本对比、曼德勃罗、撤销栈：第一次写时撞到的——整数先除再转成小数（余数已经丢了）、1..=9、a.alloc([]u32, n)、
// 单引号当字符串、null 给切片、给 List 要切片、打印 List(u8)、const 上调会改自己的方法
import std.core.collections.{List};
import std.core.mem;
import std.heap;
import std.io;

fn half(x: f64) f64 {
    return x / 2;
}

fn total(xs: []const u32) u32 {
    return xs.sum();
}

const Saved = struct {
    text: []u8 = null, // #error(S002): 'null' needs an optional type ('?T'), but []u8 is expected: an empty one is '&.{}'
};

pub fn main() void {
    fn twice(n: u32) u32 { return n * 2; } // #error(P001): a function isn't declared inside another one: put 'twice' outside, or make it a lambda, 'const twice = |x: T| => …;'
    const a = heap.gpa();
    const x: usize = 3;
    const width: usize = 320;
    _ = x / width * 3.5; // #error(S002): the two sides have different types: usize and float literal (an integer division drops the rest, so convert before it: 'x as f64 / width')
    _ = half(x / width * 2); // #error(S002): expected f64, found usize (an integer division drops the rest, so convert before it: 'x as f64 / width * 2')
    _ = half((x + 1) * 2 / width); // #error(S002): (an integer division drops the rest, so convert before it: '(x + 1) as f64 * 2 / width')
    _ = x * 1.5; // #error(S002): the two sides have different types: usize and float literal (convert the integer: 'x as f64')
    for i in [1..=9] { _ = i; } // #error(P001): write '..': the closing bracket says whether the end counts
    const rows = a.alloc([]u32, x); // #error(S010): 'Allocator.alloc' doesn't take a type; with types it's a function of that module: 'mem.alloc(a, []u32, x)'
    _ = rows;
    const parts = "a b".split(' '); // #error(S002): expected []const u8, found integer literal (a string is written with double quotes; single quotes are one character, an integer)
    _ = parts;
    const list = List(u32).init(a);
    list.push(1); // #error(S009): 'push' changes self (takes *List(u32)); declare the variable with 'var'
    _ = total(list); // #error(S002): expected []const u32, found List(u32) (its items are a slice: 'list.items')
    var text = List(u8).init(a);
    defer text.deinit();
    text.insert_slice(0, "hi");
    io.println(text); // #error(S002): this takes a string or an interpolated string, found List(u8): its text is 'text.items'
    var counts: [4]u32 = undefined;
    mem.set(&counts, 7);
}

// #not: 32bit（usize 是 32 位时变成 f64 不丢东西，不用写 as；放在最后：上面的行号不变）
