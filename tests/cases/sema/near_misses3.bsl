// 照着别的库猜的方法名：词都拼对了、只是多了或少了开头结尾的几个词——提这里的那个（std.core.text 的 Nearest）
import std.core.collections.{List};
import std.core.mem;

fn guesses(a: mem.Allocator, s: []const u8, xs: []const i32) usize {
    var n: usize = 0;
    n += s.last_index_of_byte('.') ?? 0; // #error(S012): []const u8 has no method 'last_index_of_byte'; did you mean 'last_index_of'?
    if (s.starts("a")) n += 1; // #error(S012): []const u8 has no method 'starts'; did you mean 'starts_with'?
    n += s.trim_whitespace().len; // #error(S012): []const u8 has no method 'trim_whitespace'; did you mean 'trim'?
    n += s.replace_all(a, "a", "b").len; // #error(S012): []const u8 has no method 'replace_all'; did you mean 'replace'?
    if (xs.contains_any(&.{1})) n += 1; // #error(S012): []const i32 has no method 'contains_any'; did you mean 'contains'?
    return n;
}

// 上面提的写法
fn taught(a: mem.Allocator, s: []const u8, xs: []const i32) usize {
    var n: usize = s.last_index_of(".") ?? 0;
    if (s.starts_with("a")) n += 1;
    n += s.trim().len;
    const swapped = s.replace(a, "a", "b");
    defer mem.free(a, swapped);
    n += swapped.len;
    if (xs.contains(1)) n += 1;
    return n;
}

pub fn main() void {
    var xs = List(i32).init(mem.c_allocator());
    defer xs.deinit();
    _ = guesses(mem.c_allocator(), "a.b", xs.items);
    _ = taught(mem.c_allocator(), "a.b", xs.items);
}
