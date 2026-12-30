// #output: 13 4 6
// #output: 1 2.5 yes
// #output: 2 5
// #output: 7 f32 8
// #output: 3
// 编译期的一串类型（comptime list: []const type）：能遍历、取一个当类型、排成元组；元组按编译期的下标取、一个个指着改
import std.io;
import std.core.types;

fn sizes(comptime list: []const type) usize {
    var n: usize = 0;
    for T in list { n += #size_of(T); }
    return n;
}

fn weighed(comptime list: []const type) usize {
    var n: usize = 0;
    for T, i in list, [0..) { n += #size_of(T) * i; }
    return n;
}

const all = [_]type{ u16, u32 };

fn Store(comptime parts: []const type) type {
    return struct {
        columns: types.TupleOf(parts),
        first: parts[0],

        fn of(self: *Self, T: type) *T { return &self.columns[comptime place_of(parts, T)]; }
    };
}

fn place_of(comptime list: []const type, T: type) usize {
    for X, i in list, [0..) { if (X == T) return i; }
    #compile_error("no such part");
}

fn zeroed(comptime list: []const type) types.TupleOf(list) {
    var row: types.TupleOf(list) = undefined;
    for T, i in list, [0..) { row[i] = 3 as T; }
    return row;
}

pub fn main() void {
    var n: usize = 0;
    for T in all { n += #size_of(T); }
    io.println($"{sizes(&.{ u8, u32, u64 })} {weighed(&.{ u8, u32 })} {n}");
    var s = Store(&.{ u8, f32, bool }){ .columns = .{ 1, 2.5, true }, .first = 9 };
    io.println($"{s.of(u8).*} {s.of(f32).*} {if (s.of(bool).*) "yes" else "no"}");
    var pair: .{ u8, u32 } = .{ 1, 4 };
    for *x in &pair { x.* += 1; }
    io.println($"{pair.0} {pair.1}");
    s.of(u8).* = 7;
    io.println($"{s.columns.0} {#type_name(types.TupleOf(&.{f32})).trim(".{} ")} {#size_of(types.TupleOf(&.{ u8, u32 }))}");
    io.println($"{zeroed(&.{ u8, i64 }).1}");
}
