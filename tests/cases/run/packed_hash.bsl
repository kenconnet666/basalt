// packed struct 不写 @derive 也比得了、算得出哈希（'==' 本来就是整个整数比），能当 HashMap 的键、放进元组和 @derive(.hash) 的结构体；
// 自己写了 hash 的照自己的（2026-12-31：'==' 认、'#hash' 不认）
// #output: true false true
// #output: 3 1
// #output: 7 true
// #output: true false true
import std.core.collections.{HashMap};
import std.core.mem;
import std.io;

const Castle = packed struct(u8) { wk: bool = false, wq: bool = false, level: u6 = 0 };
const Wide = packed struct(u128) { a: u100, b: u28 };
const Named = packed struct(u8) {
    a: u8,
    pub fn hash(self: Named) u64 { return self.a as u64 + 6; }
};

@derive(.eq, .hash)
const Key = struct { at: u32, castle: Castle, wide: Wide };

pub fn main() void {
    const a = mem.c_allocator();
    const x = Castle{ .wk = true, .level = 5 };
    const same = #hash(x) == #hash(Castle{ .wk = true, .level = 5 });
    const other = #hash(x) == #hash(Castle{ .wk = true, .level = 4 });
    io.println($"{same} {other} {#hash(.{ 1 as u8, x }) != #hash(.{ 2 as u8, x })}");
    var m: HashMap(Key, u32) = .{};
    defer m.deinit(a);
    const k = Key{ .at = 1, .castle = x, .wide = .{ .a = 1 << 90, .b = 3 } };
    m.put(a, k, 3);
    var n = k;
    n.wide.a = 1 << 91;
    io.println($"{m.get(k).!} {if (m.get(n) == null) 1 else 0}");
    io.println($"{#hash(Named{ .a = 1 })} {Castle{} == Castle{}}");
    const all = [_]Castle{ x, x };
    const two = [2]?Castle{ x, null };
    io.println($"{two == [2]?Castle{ x, null }} {two == [2]?Castle{ null, null }} {all[0..].eql(&.{ x, x })}");
}
