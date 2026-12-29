// 写一个键值服务器时撞上的：is 后面带竖线的名字、从 mem 里找 List
import std.io;
import std.core.mem;

const Value = union(enum) { text: []const u8, n: i32 };

fn size(v: *Value) usize {
    if (v.* is .text |s|) return s.len; // #error(P001): the name after 'is' has no bars: 'if (x is .variant s) …'
    if (v.* is .n |*n|) n.* += 1; // #error(P001): the bars go after the condition: 'if (x is .variant) |*n| …'
    if (v.* is .n) |*n| n.* += 1;
    return 0;
}

const squares = comptime { // #error(P001): a block gives no value: put the work in a function, and call it when compiling, 'const table = comptime make();'
    var out: [4]i32 = undefined;
    for *x, i in out, [0 as i32..) { x.* = i * i; }
};

pub fn main() void {
    var v = Value{ .n = 1 };
    const xs = mem.List(i32).init(mem.c_allocator()); // #error(S012): module 'mem' has no 'List': it's in 'std.core.collections': 'import std.core.collections.{List};'
    _ = xs;
    io.println($"{size(&v)}");
}
