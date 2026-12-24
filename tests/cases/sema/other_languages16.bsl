// 别的语言里容器和文本的写法（续）：List 上的 map / reduce（链式的写法，不说最像的名字）、xs[^1]、映射的下标、s.find("b")
import std.core.mem;
import std.core.collections.{List, HashMap};

fn lists(a: mem.Allocator) void {
    var xs = List(i32).init(a);
    defer xs.deinit();
    xs.push(2);
    const more = xs.map(|x| => x + 1); // #error(S012): List(i32) has no method 'map': its elements are in '.items' (a slice 'xs'), where chains start from 'seq.items(xs)'
    const sum = xs.reduce(0, |acc, x| => acc + x); // #error(S012): List(i32) has no method 'reduce': its elements are in '.items' (a slice 'xs'), where chains start from 'seq.items(xs)'
    const last = xs[^1]; // #error(S002): can't index List(i32) itself: its elements are in '.items', write '.items[i]'
    const n = xs.size(); // #error(S012): List(i32) has no method 'size'; did you mean 'len'?
    _ = .{ more, sum, last, n };
}

fn maps(a: mem.Allocator) void {
    var m = HashMap([]const u8, i32){};
    defer m.deinit(a);
    m["a"] = 1; // #error(S002): can't index HashMap([]const u8, i32): look a key up with '.get(key)', store one with '.put(a, key, value)' (it has no 'operator[]')
}

fn text(s: []const u8) void {
    const at = s.find("b"); // #error(S002): expected *Regex, found []const u8 (this takes a compiled pattern, 'regex.compile(a, "…")' from std.core.text.regex; plain text is looked for with 's.index_of("…")' (its position, or null) or 's.contains("…")')
    _ = at;
}
