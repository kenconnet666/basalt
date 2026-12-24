// 别的语言里容器和文本的写法：List 上该写在 .items 上的、映射的遍历和默认值、一个字符写成文本、文本上的 * 和 %
import std.io;
import std.core.mem;
import std.core.collections.{List, HashMap};

fn lists(a: mem.Allocator) void {
    var xs = List(i32).init(a);
    defer xs.deinit();
    xs.push(2);
    const first = xs.first(); // #error(S012): List(i32) has no method 'first': its elements are in '.items' (a slice 'xs'), where the first one is 'xs[0]'
    const got = xs.get(0); // #error(S012): List(i32) has no method 'get': its elements are in '.items' (a slice 'xs'), where the i-th one is 'xs[i]'
    const has = xs.contains(1); // #error(S012): List(i32) has no method 'contains': its elements are in '.items' (a slice), write '.items.contains(…)'
    const at = xs.indexOf(1); // #error(S012): List(i32) has no method 'indexOf': its elements are in '.items' (a slice), write '.items.index_of(…)'
    xs.sort(); // #error(S012): List(i32) has no method 'sort': its elements are in '.items' (a slice), write '.items.sort(…)'
    xs.add(1); // #error(S012): List(i32) has no method 'add'; did you mean 'push'?
    _ = .{ first, got, has, at };
}

fn maps(a: mem.Allocator) void {
    var m = HashMap([]const u8, i32){};
    defer m.deinit(a);
    const keys = m.keys(); // #error(S012): HashMap([]const u8, i32) has no method 'keys': a map is looped over with 'for e in m { … e.key … e.value … }'
    const n = m.getOrDefault("a", 0); // #error(S012): HashMap([]const u8, i32) has no method 'getOrDefault': a default for a missing key is written 'm.get(key) ?? other'
    _ = .{ keys, n };
}

fn text(s: []const u8) void {
    const a = s[0] == "a"; // #error(S002): the two sides have different types: u8 and []const u8 (one character is written with single quotes: 'a'; double quotes are a string)
    const b = "\n" != s[0]; // #error(S002): the two sides have different types: []const u8 and u8 (one character is written with single quotes: '\n'; double quotes are a string)
    const c: u8 = "x"; // #error(S002): expected u8, found []const u8 (one character is written with single quotes: 'x'; double quotes are a string)
    const d = s[0] == "ab"; // #error(S002): the two sides have different types: u8 and []const u8
    const e = s * 3; // #error(S002): '*' needs numbers, found []const u8: to repeat text write 's.repeat(a, n)' (it allocates)
    const f = "%d items" % 3; // #error(S002): '%' needs integers, found []const u8: values go into text inside a $"…" string: $"{n} items"
    _ = .{ a, b, c, d, e, f };
}

// 上面教的写法
fn taught(a: mem.Allocator, s: []const u8) i32 {
    var xs = List(i32).init(a);
    defer xs.deinit();
    xs.push(2);
    xs.push(1);
    xs.items.sort();
    var m = HashMap([]const u8, i32){};
    defer m.deinit(a);
    m.put(a, "k", 3);
    var total = xs.items[0] + (m.get("none") ?? 10);
    for e in m { total += e.value + (e.key.len as i32); }
    if (xs.items.contains(2) and (xs.items.index_of(2) ?? 9) == 1 and s[0] == 'a') total += 100;
    const twice = s.repeat(a, 2);
    defer mem.free(a, twice);
    io.println($"{twice} {total} items");
    return total;
}

pub fn main() void {
    const a = mem.c_allocator();
    _ = taught(a, "ab");
    _ = .{ lists, maps, text };
}
