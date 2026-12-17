// std 给内建类型挂的方法（syntax.md 第 8 节，用户 2026-12-11 定）：字符串上的 trim、split、starts_with……（std.core.str），
// 切片、数组上的 contains、sort、max……（std.core.slice）；接收者当第一个实参，数组当成整个的切片；字节的切片先找 str 再找 slice
// （str 里有同名的就用它：hello.count("l") 数一段；找一个字节写 index_of_byte）；字符串上的正则（matches / has_match / find）；
// 几段的 parts.join(a, sep)；数的 clamp / abs / sign / lerp……（std.core.math.num，2026-12-13 方法写法盘点时加的）
// #output: name=Ada | ok true
// #output: words x y z (3)
// #output: sorted 1 2 3 5 9 | has 5 true | max 9
// #output: reversed 3 2 1 | count of l 3
// #output: regex true false true at 4 | joined a, b, c
// #output: num 10 7 -1 1 0.625 true
import std.io;
import std.core.mem;
import std.core.regex;

pub fn main() void {
    const line = "  name = Ada  ";
    const kv = line.trim().split_once("=").!;
    io.println($"{kv.head.trim()}={kv.tail.trim()} | ok {line.trim().starts_with("name")}");
    var it = "x y z".split(" ");
    var n: usize = 0;
    io.print("words");
    while (it.next()) |w| {
        io.print($" {w}");
        n += 1;
    }
    io.println($" ({n})");
    var xs = [_]i32{ 5, 2, 9, 1, 3 };
    xs.sort();
    io.println($"sorted {xs[0]} {xs[1]} {xs[2]} {xs[3]} {xs[4]} | has 5 {xs.contains(5)} | max {xs.max().!}");
    var ys = [_]u32{ 1, 2, 3 };
    const view: []u32 = &ys;
    view.reverse();
    const hello: []const u8 = "hello world";
    io.println($"reversed {ys[0]} {ys[1]} {ys[2]} | count of l {hello.count("l")}");

    const a = mem.c_allocator();
    var re = regex.compile(a, "[0-9]+") catch return;
    const id: []const u8 = "id: 42";
    const m = id.find(&re).!;
    const parts = [_][]const u8{ "a", "b", "c" };
    const joined = (&parts).join(a, ", ") catch { re.deinit(); return; };
    io.println($"regex {"123".matches(&re)} {id.matches(&re)} {id.has_match(&re)} at {m.start} | joined {joined}");

    const speed: i32 = 15;
    const d: i32 = -7;
    const f: f64 = 0.25;
    const u: u8 = 0;
    io.println($"num {speed.clamp(0, 10)} {d.abs()} {d.sign()} {speed.sign()} {f.lerp(1.0, 0.5)} {u.sign() == 0}");
    mem.free(a, joined);
    re.deinit();
}
