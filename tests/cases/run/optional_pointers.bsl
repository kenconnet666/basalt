// #output: 6 true false | 0 true null | 9 2 null | null 77
// 可空的指针之间 as、去 const、转成数、从数转回来；[*]T 比先后（C 的库、translate-c 翻出来的天天要）
import std.io;

const Node = struct { v: u32 = 0, next: ?*Node = null };
extern fn malloc(n: usize) ?*anyopaque;
extern fn free(p: ?*anyopaque) void;

var words: [2]?[*]u8 = .{ #const_cast("ab" as [*]const u8), null }; // 全局的初值里也行

pub fn main() void {
    var xs = [_]u32{ 1, 2, 3 };
    const p: ?[*]u32 = &xs;
    const end = p.! + xs.len;
    var n: u32 = 0;
    var q = p.!;
    while (q < end) : (q += 1) n += q[0];
    io.print($"{n} {p < end} {end <= p} | ");

    const none: ?[*]u32 = null;
    io.print($"{#int_from_ptr(none)} {#int_from_ptr(p) == #int_from_ptr(&xs)} {if ((none as ?*u8) == null) "null" else "?"} | ");

    const fixed: ?[*]const u32 = p;
    #const_cast(fixed).![0] = 9;
    const back = (p as ?*anyopaque) as ?[*]u32;
    io.print($"{xs[0]} {back.![1]} {if (#const_cast(none) == null) "null" else "?"} | ");

    const node = malloc(#size_of(Node)) as ?*Node;
    node.!.* = .{ .v = 77 };
    const again = #ptr_from_int(?*Node, #int_from_ptr(node));
    io.println($"{if (#ptr_from_int(?*Node, 0) == null) "null" else "?"} {again.!.v + words[0].![0] - 'a'}");
    free(node);
}
