// 没有内容的值（void）当类型参数：HashMap(K, void) 的 put、结构体里的 void 字段、一路传下去；_ = x catch |e| { … } 的块不用给值
// #release
// #output: 2 true false
// #output: 4 2
// #output: 4 42
import std.core.collections.{HashMap};
import std.heap;
import std.io;

fn Pair(K: type, V: type) type { return struct { k: K, v: V }; }

fn put(k: i32, v: $V, n: i32) i32 {
    const p = Pair(i32, V){ .k, .v };
    const q = p;
    return q.k + n;
}

// 泛型里存下调用的结果，结果是 void 也行
fn keep(f: $F, args: $A) #return_type(F) {
    const r = #call(f, args);
    if (#TypeOf(r) == void) return;
    return r;
}

var pings: i32 = 0;
fn ping(n: i32) void { pings += n; }
fn twice(n: i32) i32 { return n * 2; }

fn odd(x: u32) !u32 { return if (x % 2 == 0) error.even else x; }

pub fn main() void {
    const a = heap.gpa();
    var m: HashMap([]const u8, void) = .{};
    defer m.deinit(a);
    m.put(a, "x", .{});
    m.put(a, "y", .{});
    m.put(a, "x", .{});
    io.println($"{m.len()} {m.contains("y")} {m.contains("z")}");
    var bad: u32 = 0;
    for x in [0 as u32 .. 4) { _ = odd(x) catch |e| { if (e == error.even) bad += 1; }; }
    io.println($"{put(1, .{} as void, 3)} {bad}");
    keep(ping, .{4 as i32});
    io.println($"{pings} {keep(twice, .{21 as i32})}");
}
