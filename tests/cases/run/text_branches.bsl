// 洞里、收插值字符串的实参里，if / switch 的分支和 ?? 的右边直接写 $"…"：走到哪支写哪支，不用先拼成一段文字
// #release
// #output: 1 file, no owner
// #output: 3 files of ann (#7)
// #output: none
// #output: a=1 b=2 | b=2 | -
// #output: circle r=1.50 | square 2x2 | point
// #output: deep: <1:[2]>
// #output: 5 left
// #output: done
// #output: user bob, user #9
// #output: calls 1
// #output: [x=3]
import std.core.fmt;
import std.core.mem;
import std.core.testing;
import std.io;

const Shape = union(enum) { circle: f64, square: u32, point };

fn files(n: u32, owner: ?[]const u8, id: u32) void {
    io.println($"{n} file{if (n == 1) "" else "s"}{if (owner) |who| $" of {who} (#{id})" else ", no owner"}");
}

fn pair(a: ?i32, b: ?i32) void {
    io.print($"{if (a) |x| $"a={x}{if (b) |y| $" b={y}" else ""}" else if (b) |y| $"b={y}" else "-"}");
}

fn shape(s: Shape) void {
    io.print(switch (s) {
        .circle => |r| $"circle r={r:.2}",
        .square => |n| $"square {n}x{n}",
        .point => "point",
    });
}

var calls: u32 = 0;
fn next() u32 { calls += 1; return calls; }

fn name(who: ?[]const u8, id: u32) void { io.print($"{who ?? $"#{id}"}"); }

pub fn main() void {
    files(1, null, 0);
    files(3, "ann", 7);
    const n: u32 = 0;
    io.println(if (n == 0) "none" else $"{n} of them");
    pair(1, 2);
    io.print(" | ");
    pair(null, 2);
    io.print(" | ");
    pair(null, null);
    io.println("");
    shape(.{ .circle = 1.5 });
    io.print(" | ");
    shape(.{ .square = 2 });
    io.print(" | ");
    shape(.point);
    io.println("");
    const on = true;
    io.println($"deep: {if (on) $"<{1}:{if (on) $"[{2}]" else "?"}>" else "off"}");
    for left in [_]u32{ 5, 0 } { io.println(if (left != 0) $"{left} left" else "done"); }
    io.print("user ");
    name("bob", 1);
    io.print(", user ");
    name(null, 9);
    io.println("");
    if (on) io.println($"calls {if (on) $"{next()}" else $"{next()}{next()}"}"); // 没走到的那支不算
    const a = testing.allocator();
    const text = fmt.alloc_print(a, if (on) $"[x={3}]" else "[]");
    defer mem.free(a, text);
    io.println(text);
}
