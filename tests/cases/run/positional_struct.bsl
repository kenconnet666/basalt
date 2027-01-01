// #output: 3 2 0|7 1 ab|true
// #Struct 照元组的样子造、带着默认值的：不是元组类型，照样一个个走、按编译期的下标取，.{} 都用默认值（2026-12-31，写实体组件系统时撞出来的）；
// #Int 的位数收任何整数类型的常量（一串类型的 .len 是 usize）
import std.core.collections.{RawList};
import std.core.mem;
import std.io;

fn ColumnsOf(comptime kinds: []const type) type {
    comptime var fs: [kinds.len]#StructField = undefined;
    for K, i in kinds, [0..) { fs[i] = .{ .name = comptime $"{i}", .type = RawList(K), .default = RawList(K){} }; }
    return #Struct(&fs);
}

fn Store(comptime kinds: []const type) type {
    const Mask = #Int(.unsigned, kinds.len);
    const Columns = ColumnsOf(kinds);
    return struct {
        mask: Mask = 0,
        columns: Columns = .{},

        comptime fn index_of(T: type) usize {
            for K, i in kinds, [0..) { if (K == T) return i; }
            #compile_error($"{#type_name(T)} isn't one of them");
        }

        fn put(self: *Self, a: mem.Allocator, x: $T) void {
            self.mask |= 1 as Mask << index_of(T);
            self.columns[index_of(T)].push(a, x);
        }

        fn of(self: *const Self, T: type) []const T { return self.columns[index_of(T)].items; }

        fn deinit(self: *Self, a: mem.Allocator) void { for *c in &self.columns { c.deinit(a); } }
    };
}

pub fn main() void {
    const a = mem.c_allocator();
    var s = Store(&.{ i32, []const u8, bool }){};
    defer s.deinit(a);
    for n in [_]i32{ 7, 8, 9 } { s.put(a, n); }
    s.put(a, "ab" as []const u8);
    s.put(a, "cd" as []const u8);
    for c, i in &s.columns, [0..) { io.print($"{if (i == 0) "" else " "}{c.items.len}"); }
    io.println($"|{s.of(i32)[0]} {s.columns.1.items.len - 1} {s.of([]const u8)[0]}|{s.mask == 3 and #bits(#TypeOf(s.mask)) == 3}");
}
