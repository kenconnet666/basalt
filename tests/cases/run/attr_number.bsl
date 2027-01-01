// 属性里只有一个字段没有默认值时字面量直接是它（@Pb(5)，2026-12-31）；comptime #attr(f, X) ?? #compile_error(…)
// 有这个属性时右边不算（原来照报）；#attr(T, X) == null、if (#attr(T, X)) |v| 编译期就知道，走不到的那支不查；泛型里拿到一张表问它的键、值是什么类型
// #output: name 1 auto, delta 2 zigzag
// #output: mail 5 auto
// #output: 7 飞行
// #output: plain row row
import std.core.collections.{HashMap, SortedMap};
import std.core.mem;
import std.io;

const How = enum { auto, zigzag };
const Pb = struct { n: u32, how: How = .auto };
const Person = struct { @Pb(1) name: []const u8 = "", @Pb(.{ .n = 2, .how = .zigzag }) delta: i32 = 0 };
const Contact = union(enum) { none, @Pb(5) mail: []const u8 };

fn numbers(T: type) []const u8 {
    comptime var s: []const u8 = "";
    for f in #fields(T) {
        const pb = comptime #attr(f, Pb) ?? #compile_error($"'{f.name}' has no @Pb number");
        s = $"{s}{if (s.len == 0) "" else ", "}{f.name} {pb.n} {#tag_name(pb.how)}";
    }
    return s;
}

@Row
const Line = struct { id: u32 };
const Row = struct {};

fn shape(T: type) []const u8 {
    if (#attr(T, Row) == null) {
        if (T == Line) #compile_error("Line is a row");
        return "plain";
    }
    return "row";
}

fn shape_again(T: type) []const u8 {
    return if (#attr(T, Row)) |_| "row" else #compile_error("only rows come here");
}

fn first(m: *const $M) struct { key: M.Key, value: M.Value } {
    for e in m { return .{ .key = e.key, .value = e.value }; }
    #panic("empty");
}

pub fn main() void {
    io.println(numbers(Person));
    for v in #fields(Contact) {
        const pb = comptime #attr(v, Pb) ?? continue;
        io.println($"{v.name} {pb.n} {pb.how}");
    }
    const a = mem.c_allocator();
    var m: HashMap(u32, []const u8) = .{};
    defer m.deinit(a);
    m.put(a, 7, "飞行");
    var t: SortedMap(u32, []const u8) = .{};
    defer t.deinit(a);
    t.put(a, 7, "飞行");
    const x = first(&m);
    io.println($"{first(&t).key} {x.value}");
    io.println($"{shape(Person)} {shape(Line)} {shape_again(Line)}");
}
