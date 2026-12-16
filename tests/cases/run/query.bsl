// 查询写法（syntax.md 第 14 节）：整个查询展开成循环——from 写成 for（数组、切片、lo..hi、List、有 next() / iter() 的），
// where 写成 if，let / select … into 是局部变量（范围变量在体里也看得见，不能和捕获同名）；for y in (查询) 的 break 跳出整个、continue 到最里层的下一个；
// into list(a) 收进 List（mem.Error!List(T)，分配不了时放掉收了的、交出错误）；orderby 先收成记录、排好（稳定）再接着查；
// join 是又一层循环加比键；group … by … into map(a) 收成 HashMap(K, List(V))；into set(a) 收成 Set(T)；
// 聚合 into count / sum / min / max / first / last / any / all / avg 不分配，min / max / first / last / avg 是 ?T
// #output: adults: ada cy
// #output: pairs: 20 40
// #output: list: 2 36 70
// #output: again: 37 71
// #output: set: 3 sum 12
// #output: into: 2 4 more 6
// #output: labeled: 0-0 0-1 1-0
// #output: full: error.out_of_memory
// #output: sorted: ada cy / cy ada bob
// #output: join: ada:tea ada:pen cy:map
// #output: group: london 2 ada cy / paris 1 bob
// #output: agg: 2 118 12 70 true ada cy true false 39.3 2
import std.io;
import std.core.mem;
import std.core.collections;

const User = struct { name: []const u8, age: u32, city: []const u8 };
const Order = struct { user: []const u8, item: []const u8 };

// 只认 next() 的迭代器
const Countdown = struct {
    n: u32,

    pub fn next(self: *Countdown) ?u32 {
        if (self.n == 0) return null;
        self.n -= 1;
        return self.n;
    }
};

fn collect_big(a: mem.Allocator, xs: []const u32) mem.Error!collections.List(u32) {
    return from x in xs where x > 1 select x into list(a);
}

pub fn main() anyerror!void {
    const users = [_]User{
        .{ .name = "ada", .age = 36, .city = "london" },
        .{ .name = "bob", .age = 12, .city = "paris" },
        .{ .name = "cy", .age = 70, .city = "london" },
    };
    io.print("adults:");
    for name in (from u in users where u.age >= 18 select u.name) { io.print($" {name}"); }
    io.println("");

    io.print("pairs:");
    for v in (from i in [0..4) from j in [0..i) let s = i + j where s % 2 == 0 select s * 10) {
        if (v > 40) break;
        io.print($" {v}");
    }
    io.println("");

    const a = mem.c_allocator();
    var adults = from u in users where u.age >= 18 select u.age into list(a) catch |err| return err;
    io.println($"list: {adults.items.len} {adults.items[0]} {adults.items[1]}");
    io.print("again:");
    for x in (from n in adults select n + 1) { io.print($" {x}"); }
    io.println("");

    var seen: collections.Set(u32) = .{};
    for left in (from c in Countdown{ .n = 4 } where c > 0 select c) { _ = seen.put(a, left) catch |err| { seen.deinit(a); adults.deinit(a); return err; }; }
    var total: u32 = 0;
    for d in (from k in seen select k * 2) { total += d; }
    io.println($"set: {seen.len()} sum {total}");

    io.print("into:");
    for z in (from x in [_]u32{ 1, 2, 3 } select x * 2 into y where y != 6 or true select y) {
        if (z == 6) {
            io.print(" more");
        }
        io.print($" {z}");
    }
    io.println("");

    io.print("labeled:");
    outer: for p in (from i in [0..3) from j in [0..2) select .{ i, j }) {
        if (p.0 == 1 and p.1 == 1) break :outer;
        if (p.0 == 2) continue;
        io.print($" {p.0}-{p.1}");
    }
    io.println("");

    var buf: [8]u8 = undefined;
    var fb = mem.FixedBuffer.init(&buf);
    const many = [_]u32{ 5, 6, 7, 8, 9 };
    if (collect_big(fb.allocator(), &many)) |_| io.println("full: fits") else |e| io.println($"full: error.{e}");

    var names = from u in users where u.age >= 18 orderby u.name select u.name into list(a) catch |err| { seen.deinit(a); adults.deinit(a); return err; };
    var old_first = from u in users let years = u.age orderby years descending, u.name select u.name into list(a) catch |err| { names.deinit(a); seen.deinit(a); adults.deinit(a); return err; };
    io.println($"sorted: {names.items[0]} {names.items[1]} / {old_first.items[0]} {old_first.items[1]} {old_first.items[2]}");

    const orders = [_]Order{ .{ .user = "ada", .item = "tea" }, .{ .user = "cy", .item = "map" }, .{ .user = "ada", .item = "pen" } };
    io.print("join:");
    for p in (from u in users join o in orders on u.name equals o.user select .{ u.name, o.item }) { io.print($" {p.0}:{p.1}"); }
    io.println("");

    var by_city = from u in users group u.name by u.city into map(a) catch |err| { old_first.deinit(a); names.deinit(a); seen.deinit(a); adults.deinit(a); return err; };
    const release: Fn() void = || => {
        var it = by_city.iter();
        while (it.next()) |e| e.value.deinit(a);
    };
    const london = by_city.get_ptr("london").?;
    const paris = by_city.get_ptr("paris").?;
    io.println($"group: london {london.items.len} {london.items[0]} {london.items[1]} / paris {paris.items.len} {paris.items[0]}");

    const n_adults = from u in users where u.age >= 18 select u into count;
    const age_sum = from u in users select u.age into sum;
    const youngest = from u in users select u.age into min;
    const oldest = from u in users select u.age into max;
    const nobody = from u in users where u.age > 100 select u.age into max;
    const first_l = from u in users where u.city.len == 6 select u.name into first;
    const last_l = from u in users select u.name into last;
    const any_kid = from u in users select u.age < 18 into any;
    const all_kids = from u in users select u.age < 18 into all;
    const mean = from u in users select u.age into avg;
    var cities = from u in users select u.city into set(a) catch |err| { release(); by_city.deinit(a); old_first.deinit(a); names.deinit(a); seen.deinit(a); adults.deinit(a); return err; };
    io.println($"agg: {n_adults} {age_sum} {youngest.?} {oldest.?} {nobody == null} {first_l.?} {last_l.?} {any_kid} {all_kids} {mean.?:.1} {cities.len()}");
    cities.deinit(a);
    release(); by_city.deinit(a);
    old_first.deinit(a);
    names.deinit(a);
    seen.deinit(a);
    adults.deinit(a);
}
