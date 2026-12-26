// 类型函数（fn Pair(T: type) type { return struct { … }; }）造的类型也能推：参数写 Pair($T)，套着的、指针、方法里一样
// #output: 3 abab
// #output: [2, 4] 2
// #output: 8
import std.core.collections.{List};
import std.core.mem;
import std.io;

fn Pair(T: type) type {
    return struct {
        a: T, b: T,

        pub fn join(self: *const Pair(T), f: Fn(T, T) $R) R {
            return f(self.a, self.b);
        }
    };
}

fn Tree(K: type, comptime width: usize) type {
    return struct { keys: [width]K, kids: []const Tree(K, width) = &.{} };
}

fn both(p: Pair($T), f: Fn(T, T) T) T {
    return f(p.a, p.b);
}

fn firsts(a: mem.Allocator, xs: []const Pair($T)) List(T) {
    var out = List(T).init(a);
    for x in xs { out.push(x.a); }
    return out;
}

fn count(t: *const Tree($K, 2)) usize {
    var n: usize = t.keys.len;
    for *k in t.kids { n += count(k); }
    return n;
}

pub fn main() void {
    const n = both(Pair(i32){ .a = 1, .b = 2 }, |x, y| => x + y);
    const s = Pair([]const u8){ .a = "ab", .b = "ab" }.join(|x, y| => x == y);
    io.println($"{n} {if (s) "abab" else "?"}");
    const a = mem.c_allocator();
    var ps = [_]Pair(u32){ .{ .a = 2, .b = 3 }, .{ .a = 4, .b = 5 } };
    var fs = firsts(a, &ps);
    defer fs.deinit();
    io.println($"{fs.items:?} {fs.items.len}");
    const leaf = Tree(u8, 2){ .keys = .{ 1, 2 } };
    const root = Tree(u8, 2){ .keys = .{ 3, 4 }, .kids = &.{ leaf, .{ .keys = .{ 5, 6 }, .kids = &.{leaf} } } };
    io.println($"{count(&root)}");
}
