// 参数的默认值指着后面的常量，而那个常量的类型、用它的方法又排在别的类型后面：先后怎么排都不该说“自己依赖自己”
// #output: Jan 1
// #output: Feb 2
// #output: left right left
import std.io;

const Value = union(enum) { none, day: Day, when: When };

const Day = struct {
    n: usize,

    fn text(self: Day, names: *const Names = &english) []const u8 { return names.months[self.n]; }
};

const When = struct {
    n: usize,

    fn text(self: When, names: *const Names = &english) []const u8 { return names.months[self.n]; }
};

const Names = struct { months: [2][]const u8, count: usize = 2 };

const english = Names{ .months = .{ "Jan", "Feb" } };

// 两个常量互相指着：类型写在值前面，不用另外标
const Node = struct { name: []const u8, next: *const Node };

const left = Node{ .name = "left", .next = &right };

const right = Node{ .name = "right", .next = &left };

pub fn main() void {
    const all = [_]Value{ .{ .day = .{ .n = 0 } }, .{ .when = .{ .n = 1 } }, .none };
    for v in all {
        switch (v) {
            .none => {},
            .day => |d| io.println($"{d.text()} {d.n + 1}"),
            .when => |w| io.println($"{w.text()} {w.n + 1}"),
        }
    }
    io.println($"{left.name} {left.next.name} {left.next.next.name}");
}
