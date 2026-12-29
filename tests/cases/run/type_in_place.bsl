// #output: 3 7 on
// #output: fast slow 12
// #output: 1 2 true
// #output: tick 3
// #output: 5 0 0
// #output: b 2
// 就地写的类型带默认值、方法，或者是枚举、联合：写的那一处自己的类型（2026-12-28，自己定的）
import std.io;
import std.core.collections.{List};
import std.core.mem;

// 参数的：叫 add.q；调用处照样写 .{ … }
fn add(q: struct { a: i64, b: i64 = 1 }) i64 { return q.a + q.b; }

fn speed(mode: enum { fast, slow } = .fast) []const u8 { return #tag_name(mode); }

fn area(s: union(enum) { square: i32, flat }) i32 {
    return switch (s) { .square => |n| n * n, .flat => 0 };
}

// 界面的状态这种：给一个类型，拿回指着它的
const Store = struct {
    @align(16) room: [64]u8 = undefined,

    fn state(self: *Store, T: type) *T {
        const p = &self.room as *anyopaque as *T;
        p.* = .{};
        return p;
    }
};

fn count_of(T: type, xs: []const T) usize {
    // 泛型的实例里也是自己的（各个实例各一份）
    var seen = List(struct { x: T, n: u32 = 1 }).init(std_a());
    defer seen.deinit();
    for x in xs { seen.push(.{ .x = x }); }
    var n: u32 = 0;
    for s in seen.items { n += s.n; }
    return n;
}

fn std_a() mem.Allocator { return mem.c_allocator(); }

// 全局、字段里套在别的类型里面的
const Shelf = struct { rows: []const struct { name: []const u8, n: u32 = 2 } };
var shelf = Shelf{ .rows = &.{ .{ .name = "a" }, .{ .name = "b" } } };

pub fn main() void {
    const on = add(.{ .a = 2 });
    io.println($"{on} {add(.{ .a = 3, .b = 4 })} on");
    io.println($"{speed()} {speed(.slow)} {area(.{ .square = 3 }) + area(.flat) + 3}");
    var store = Store{};
    const s = store.state(struct {
        a: i32 = 1, b: i32 = 2,
        fn sorted(self: *const Self) bool { return self.a < self.b; }
    });
    io.println($"{s.a} {s.b} {s.sorted()}");
    // lambda 的体试查一遍、再真查：两遍是同一个类型
    const tick: Fn(i32) i32 = |n| => {
        const t = store.state(struct { n: i32 = 0 });
        t.n += n;
        return t.n;
    };
    io.println($"tick {tick(3)}");
    io.println($"{count_of(u8, "hello")} {count_of(i32, &.{})} {area(.flat)}");
    io.println($"{shelf.rows[1].name} {shelf.rows[1].n}");
}
