// 起了别名的长容器还是那个容器（2027-01-01）：显示的名字换成别名以后，认是不是映射、列表的地方拿本来的名字认
// #output: k a b
// #output: k a b
// #output: 1 2
import std.io;
import std.core.mem;
import std.core.collections.{HashMap, SortedMap};

const Registry = HashMap([]const u8, HashMap([]const u8, []const u8)); // 名字长过 48 个字母的会顶替
const Ages = SortedMap(u32, struct { a_rather_long_name: u32, another_long_name: u32 });

fn show(m: *const Registry) void {
    for k, *v in m { for a, b in v { io.println($"{k} {a} {b}"); } }
}

pub fn main() void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var m: Registry = .{};
    m.get_or_put(a, "k", .{}).put(a, "a", "b");
    show(&m);
    for k, *v in m { for x, y in v { io.println($"{k} {x} {y}"); } }
    var s: Ages = .{};
    s.put(a, 1, .{ .a_rather_long_name = 2, .another_long_name = 3 });
    for k, v in s { io.println($"{k} {v.a_rather_long_name}"); }
}
