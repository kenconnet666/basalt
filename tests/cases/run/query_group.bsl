// group … into g：分组以后接着查（g 是 Group(K, V)：g.key、count / sum / min / max / avg / any / all / first / last，和 from x in g 以外的成员）。
// 后面的 where 是 HAVING、orderby 在组上排、select 取组的东西；前面还能 orderby（再分组时成员的先后跟着排好的）。每个分界（orderby、group into）
// 之后的“排序 / 分好组再一条条接着查”放在前面那个循环之后，不是循环体里
// #output: busy: london 2 106 70
// #output: by city desc: paris london
// #output: sorted members: paris 12-12 london 36-70
// #output: kids: paris
// #output: avg: london 53.0 paris 12.0
// #output: sum by city: london 106 paris 12
import std.io;
import std.core.mem;

const User = struct { name: []const u8, age: u32, city: []const u8 };

pub fn main() !void {
    const users = [_]User{
        .{ .name = "ada", .age = 36, .city = "london" },
        .{ .name = "bob", .age = 12, .city = "paris" },
        .{ .name = "cy", .age = 70, .city = "london" },
    };
    const a = mem.c_allocator();

    // 人数大于 1 的城市（HAVING）
    var busy = from u in users group u by u.city into g where g.count() > 1 select .{ .city = g.key, .n = g.count(), .sum = g.sum(|x| => x.age), .oldest = g.max(|x| => x.age).! } collect list(a);
    defer busy.deinit(a);
    for r in busy.items { io.println($"busy: {r.city} {r.n} {r.sum} {r.oldest}"); }

    // 组上 orderby（降序）
    var cities = from u in users group u by u.city into g orderby g.key descending select g.key collect list(a);
    defer cities.deinit(a);
    io.print("by city desc:");
    for c in cities.items { io.print($" {c}"); }
    io.println("");

    // 分组前 orderby：成员按年龄排好再分组
    var members = from u in users orderby u.age group u by u.city into g select .{ .city = g.key, .first = g.first().!.age, .last = g.last().!.age } collect list(a);
    defer members.deinit(a);
    io.print("sorted members:");
    for m in members.items { io.print($" {m.city} {m.first}-{m.last}"); }
    io.println("");

    // 组里有没有人是小孩
    var kids = from u in users group u by u.city into g where g.any(|x| => x.age < 18) select g.key collect list(a);
    defer kids.deinit(a);
    io.println($"kids: {kids.items[0]}");

    var avgs = from u in users group u by u.city into g select .{ .city = g.key, .avg = g.avg(|x| => x.age).! } collect list(a);
    defer avgs.deinit(a);
    io.print("avg:");
    for r in avgs.items { io.print($" {r.city} {r.avg:.1}"); }
    io.println("");

    var sums = from u in users group u by u.city into g select .{ .city = g.key, .total = g.sum(|x| => x.age) } collect list(a);
    defer sums.deinit(a);
    io.print("sum by city:");
    for r in sums.items { io.print($" {r.city} {r.total}"); }
    io.println("");
}
