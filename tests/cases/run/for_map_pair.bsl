// for k, v in m：两个捕获是一张表一项的键和值；*v 指着表里那个值，_ 不要那一半；调用给的表也行。
// parse(s) is error.x：出了错、就是这个错误；只算一次，is not 反过来
// #output: 1=10 2=20 sum 33
// #output: 11 21 keys 3
// #output: true false false true calls 4
// #output: empty
// #output: 0:1 1:2 / 1-10 2-20 / 5 6

import std.core.collections.{ArrayHashMap, HashMap};
import std.core.mem;
import std.io;

var calls: i32 = 0;

fn half(n: i32) !i32 {
    calls += 1;
    if (n < 0) return error.negative;
    if (n % 2 != 0) return error.odd;
    return n / 2;
}

fn table(a: mem.Allocator) ArrayHashMap(i32, i32) {
    var m = ArrayHashMap(i32, i32){};
    m.put(a, 1, 10);
    m.put(a, 2, 20);
    return m;
}

fn total(m: *const ArrayHashMap(i32, i32)) i32 {
    var sum: i32 = 0;
    for k, v in m { sum += k + v; }
    return sum;
}

// 和别的序列一起走：表占两个，别的占一个
fn beside(m: *ArrayHashMap(i32, i32)) void {
    for k, _, i in m, [0..) { io.print($"{i}:{k} "); }
    for _, *v, i in m, [1..) { v.* = i as i32 * 10; }
    io.print("/ ");
    for i, k, v in [0..), m { _ = i; io.print($"{k}-{v} "); }
    io.print("/");
    for _, _, i in m, [5..) { io.print($" {i}"); }
    io.println("");
}

pub fn main() void {
    const a = mem.c_allocator();
    var m = table(a);
    defer m.deinit(a);
    for k, v in m { io.print($"{k}={v} "); }
    io.println($"sum {total(&m)}");
    for _, *v in m { v.* += 1; }
    var keys: i32 = 0;
    for k, _ in m { keys += k; }
    for _, v in m { io.print($"{v} "); }
    io.println($"keys {keys}");
    io.println(
        $"{half(-2) is error.negative} {half(3) is error.negative} {half(4) is error.odd} {half(4) is not error.odd} calls {calls}"
    );
    const r = half(-2);
    if (r is error.odd) io.println("odd") else if (r is not error.negative) io.println("fine");
    var none = HashMap([]const u8, i32){};
    defer none.deinit(a);
    for k, v in none { io.println($"{k} {v}"); }
    io.println("empty");
    var again = table(a);
    defer again.deinit(a);
    beside(&again);
}
