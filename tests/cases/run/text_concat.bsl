// 收插值字符串的地方，几段用 ++ 接起来：一行写不下拆开写；每段走到时才写，洞各算一次
// #output: 3 files, 12 bytes, 2 unchanged
// #output: a1b2c none
// #output: a1b2c 7 more!
// #output: [x=5 y=6]
// #output: calls 6
import std.core.fmt;
import std.core.mem;
import std.heap;
import std.io;

var calls: usize = 0;

fn next() usize {
    calls += 1;
    return calls;
}

fn say(more: usize) void {
    calls = 0;
    io.println($"a{next()}" ++ $"b{next()}" ++ "c " ++ (if (more > 0) $"{more} more!" else "none"));
}

pub fn main() !void {
    const files = 3;
    calls = 12;
    const bytes = calls; // 运行时的
    io.println($"{files} files, {bytes} bytes, "
        ++ $"{bytes / 6} unchanged");
    say(0);
    say(7);
    const a = heap.gpa();
    const s = fmt.alloc_print(a, $"[x={next() + 2} " ++ $"y={next() + 2}]");
    defer mem.free(a, s);
    io.println(s);
    io.println("calls " ++ $"{next() + 1}");
}
