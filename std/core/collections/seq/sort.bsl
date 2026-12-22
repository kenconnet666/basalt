//*
序列的排序（Seq.order_by / order_by_desc / then_by / then_by_desc；同 C# 的 OrderBy / ThenBy、Kotlin 的 sortedBy / thenBy、
Java 的 Comparator.comparing().thenComparing()）：order_by 当场把前面的收进一个 List（要分配器，写在调用处），
第一次取的时候按键排好（稳定：键一样的保持原来的先后）；then_by 再加一层键。键的链是编译期的类型（By 套 By），不另造闭包。
键怎么比：文本按字节的字典序，bool 是 false 在前，可空的 null 在前，别的用 <。
*//

import std.core.mem;
import std.core.collections.list.{RawList};
import std.core.collections.sort;

// 两个键比大小：负数是 x 在前、0 是一样、正数是 y 在前
pub fn order_of(K: type, x: K, y: K) i32 {
    if (comptime #type_kind(K) == .optional) {
        const xv = x ?? return if (y == null) 0 else -1;
        const yv = y ?? return 1;
        return order_of(#elem(K), xv, yv);
    } else if (comptime K == []const u8 or K == []u8) {
        const n = #min(x.len, y.len);
        for i in [0..n) {
            if (x[i] != y[i]) return if (x[i] < y[i]) -1 else 1;
        }
        return if (x.len < y.len) -1 else if (x.len > y.len) 1 else 0;
    } else if (comptime K == bool) {
        return if (x == y) 0 else if (!x) -1 else 1;
    } else {
        return if (x < y) -1 else if (y < x) 1 else 0;
    }
}

// 键的链的头：什么都不比
pub const NoKey(T: type) = struct {
    pub fn cmp(self: Self, x: *const T, y: *const T) i32 {
        _ = self;
        _ = x;
        _ = y;
        return 0;
    }
};

// 先按 prev 比，一样再按 f 的键比（desc 时反过来）
pub const By(T: type, K: type, P: type) = struct {
    prev: P,
    f: Fn(T) K,
    desc: bool,

    pub fn cmp(self: Self, x: *const T, y: *const T) i32 {
        const c = self.prev.cmp(x, y);
        if (c != 0) return c;
        const o = order_of(K, self.f(x.*), self.f(y.*));
        return if (self.desc) -o else o;
    }
};

// order_by 给的一节：收好的元素、键的链；第一次 next 时排序
pub const Sorted(T: type, Ks: type) = struct {
    a: mem.Allocator,
    items: RawList(T),
    keys: Ks,
    i: usize = 0,
    sorted: bool = false,

    pub const Keys = Ks;

    fn ensure_sorted(self: *Self) void {
        if (self.sorted) return;
        self.sorted = true;
        const ks = self.keys;
        sort.sort_by(self.a, self.items.items, |x, y| => ks.cmp(x, y) < 0);
    }

    pub fn next(self: *Self) ?T {
        self.ensure_sorted();
        if (self.i >= self.items.items.len) return null;
        defer self.i += 1;
        return self.items.items[self.i];
    }

    pub fn deinit(self: *Self) void {
        self.items.deinit(self.a);
    }
};

// then_by 前面要是排序的一节
pub fn KeysOf(I: type) type {
    if (comptime !#has_decl(I, "Keys"))
        #compile_error("seq: then_by / then_by_desc come right after order_by / order_by_desc / then_by");
    return I.Keys;
}

import std.core.testing;
import .index.{items};

const Person = struct { name: []const u8, age: i32, city: ?[]const u8 };

test "order_by / then_by：多个键、降序、稳定、文本和可空的键" {
    const a = testing.allocator();
    const people = [_]Person{
        .{ .name = "cy", .age = 30, .city = "rome" },
        .{ .name = "ada", .age = 36, .city = null },
        .{ .name = "bob", .age = 30, .city = "oslo" },
        .{ .name = "dee", .age = 36, .city = "rome" },
    };
    var by_age = items(people[0..]).order_by(a, |p| => p.age).then_by(|p| => p.name).map(|p| => p.name).collect(a);
    defer by_age.deinit(a);
    try #expect(by_age.items[0] == "bob"
        and by_age.items[1] == "cy"
        and by_age.items[2] == "ada"
        and by_age.items[3] == "dee");
    var desc = items(people[0..])
        .order_by_desc(a, |p| => p.age)
        .then_by_desc(|p| => p.city)
        .map(|p| => p.name)
        .collect(a);
    defer desc.deinit(a);
    try #expect(desc.items[0] == "dee" and desc.items[1] == "ada" and desc.items[2] == "cy" and desc.items[3] == "bob"); // null 在前，降序在后
    var stable = items(people[0..]).order_by(a, |p| => p.age).map(|p| => p.name).collect(a); // 键一样的保持原来的先后
    defer stable.deinit(a);
    try #expect(stable.items[0] == "cy" and stable.items[1] == "bob");
}
